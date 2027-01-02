"""On a fresh dev/vm with a trial, from the agOS tree:
python3 -IS path/to/eval/test_left.py host /nix/store/.../bin/eval path/to/daab7f29/eval
The VM and eval/box.blood here are the system and old ruler. The new ruler is beside this file.
"""
from collections import Counter
import contextlib
import errno
import json
import math
import os
from pathlib import Path
import runpy
import select
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time


here = Path(__file__).resolve().parent
clock = time.monotonic
trial = Path("/run/agos-guard/trial.json")


def run(*args, **kw):
    return subprocess.run(args, capture_output=True, check=True, timeout=60, **kw).stdout


def network_errors(tool):
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        net = root / "12/ns/net"
        net.parent.mkdir(parents=True)
        net.touch()
        # A second PID disappears. Then it has a real error after the first good row.
        (root / "13").mkdir()
        assert run(tool, "networks", root) == f"{os.getuid()} {net.stat().st_ino}\n".encode()
        (root / "13/ns").symlink_to("ns")
        for path, entry, code in [(root, "13/ns/net", errno.ELOOP), (root / "missing", "missing", errno.ENOENT)]:
            job = subprocess.run([tool, "networks", path], capture_output=True, timeout=5)
            assert job.returncode == 1 and not job.stdout
            assert f"networks: {root / entry}: errno {code}".encode() in job.stderr
        # Run as the unprivileged host user. Simulate a denied ns/net with and without a live task.
        (root / "13/ns").unlink()
        (root / "13/ns").mkdir(mode=0)
        (root / "13/stat").touch()
        job = subprocess.run([tool, "networks", root], capture_output=True, timeout=5)
        assert job.returncode == 1 and not job.stdout
        assert f"networks: {root}/13/ns/net: errno {errno.EACCES}".encode() in job.stderr
        (root / "13/stat").unlink()
        assert run(tool, "networks", root) == f"{os.getuid()} {net.stat().st_ino}\n".encode()
        print("PASS vanished PID, link loop, missing proc and access denied", flush=True)


def host(tool, rejected):
    network_errors(tool)
    ssh = ["dev/vm", "ssh"]
    run(*ssh, tool + " prepare G6")
    run(*ssh, "mkdir eval/rejected && ln -s " + tool + " eval/eval")
    for name, path in [("old.blood", Path("eval/box.blood")), ("box.blood", here / "box.blood"),
                       ("rejected/box.blood", rejected / "box.blood"), ("rejected/processes.py", rejected / "processes.py"),
                       ("test_left.py", Path(__file__)), ("processes.py", Path(tool).with_name("processes.py"))]:
        run(*ssh, "cat >eval/" + name, input=path.read_bytes())
    run(*ssh, "cd eval && mkdir controls && cp trace/before controls/ && touch controls/proof")
    command = "cd eval/controls && exec python3 -IS ../test_left.py "

    def guest(words):
        subprocess.run([*ssh, command + words], check=True, timeout=160)

    inside = 'import time; open("/proc/self/comm", "w").write("eval-in-box"); print("ready", flush=True); time.sleep(45)'
    for name, action in [("watch", "agos-box watch --stay"),
                         ("run", f"agos box run -- python3 -IS -c '{inside}'")]:
        with subprocess.Popen([*ssh, "cd eval/app && echo $$ && exec " + action],
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as child:
            pid = int(child.stdout.readline())
            assert child.stdout.readline().strip()
            guest(f"{name} {pid}")
            child.wait(15)
    guest("detached")
    guest("guard")
    guest("times")


def literal(source, name):
    return source.split('const ' + name + ': str = r#"', 1)[1].split('"#', 1)[0]


def script(old=False, observe=False, kind="all", marks=False, rejected=False):
    folder = here / "rejected" if rejected else here
    source = (folder / ("old.blood" if old else "box.blood")).read_text()
    parts = ["set -o pipefail", "kind=" + kind]
    if not old:
        parts.append(literal(source, "SNAPSHOT"))
        if observe:
            parts.append("scanner=../test_left.py")
    parts.append(literal(source, "OTHERS"))
    trace = literal(source, "TRACE")
    if marks:
        # Identical shell builtins just outside cat and find in both real lists. No extra processes.
        trace = trace.replace('look() {', 'look() {\n    echo "$1 start $EPOCHREALTIME" >&2')
        trace = trace.replace('} 3>&1', '} 3>&1\n    echo "$1 end $EPOCHREALTIME" >&2')
    parts.append(trace)
    return ["bash", "-c", "; ".join(parts), "bash", str(folder / "eval")]


def observed():
    # On this same snapshot replay the rejected rule for *all* SSH logins, and a loss of logind evidence.
    code = runpy.run_path(str(here / "processes.py"))
    trace, guard = code["trace"], code["guard"]
    cost = None

    def timed_sessions(folder):
        nonlocal cost
        began = clock()
        leaders = code["sessions"](folder)
        cost = 1000 * (clock() - began)
        return leaders

    def replay(ps, leaders, again):
        actual = guard(ps, leaders, again)
        broad = guard(ps, set(ps), ps)
        missing = list(code["lines"](ps, int(sys.argv[1]), "test", guard(ps, set(), again)))
        Path("proof").write_text(json.dumps([sorted(actual), sorted(broad), missing, cost]))
        return actual

    trace.__globals__.update(guard=replay, sessions=timed_sessions)
    trace(int(sys.argv[1]))


def check(name, broken, correct):
    if broken:
        raise AssertionError(name + " did not catch the broken rule")
    print("RED", name, flush=True)
    if not correct:
        raise AssertionError(name)
    print("PASS", name, flush=True)


def current(cmd):
    rows = run(*cmd).decode().splitlines()
    assert len(rows) > 100
    return rows


def left(rows):
    return Counter(rows) - Counter(Path("before").read_text().splitlines())


def has(rows, pid):
    return any(r.startswith("process ") and r.partition("\t")[2].split(":")[1] == str(pid) for r in rows)


def removed(name, pid):
    cmd = script(observe=True)
    # Keep the foreground launcher alive through rm. The watcher stays by itself for five seconds.
    if name == "run":
        inside, = [row for row in current(script()) if row.startswith("process eval-in-box\t")]
        _, host_pid, _, device, inode = inside.split("\t")[1].split(":")
        actual = run("sudo", "stat", "-L", "-c", "%d:%i", f"/proc/{host_pid}/exe").decode().strip()
        assert actual == f"{device}:{inode}"
        print("PASS executable of a process in the box", flush=True)
        os.kill(pid, signal.SIGSTOP)
    try:
        run("agos", "box", "rm", cwd=here / "app")
        rows = left(current(cmd))
        _, broad, _, _ = json.loads(Path("proof").read_text())
        check(name + " over SSH after rm", pid not in broad, has(rows, pid))
    finally:
        if name == "run":
            os.kill(pid, signal.SIGCONT)


@contextlib.contextmanager
def survivor(name):
    # A new session, reparented when the launcher exits. One signal starts its last 300 ms.
    start = """import os, signal, sys, time
open('/proc/self/comm', 'w').write(sys.argv[1])
signal.signal(signal.SIGUSR1, lambda *_: None)
print(os.getpid(), flush=True)
signal.pause()
time.sleep(.300)
"""
    launch = """import subprocess,sys
subprocess.Popen([sys.executable,'-IS','-c',*sys.argv[1:]],start_new_session=True,
    stdin=subprocess.DEVNULL,stdout=open('pid','w'),stderr=subprocess.DEVNULL)
"""
    run("python3", "-IS", "-c", launch, start, name)
    until = clock() + 2
    while not Path("pid").read_text().strip():
        assert clock() < until
        time.sleep(.005)
    pid = int(Path("pid").read_text())
    try:
        assert os.getsid(pid) == pid
        yield pid
    finally:
        with contextlib.suppress(ProcessLookupError):
            os.kill(pid, signal.SIGKILL)


def expire():
    # Only in the disposable guest, in a private mount namespace that ends with this process.
    assert trial.exists() and Path.cwd() == Path("/home/agent/eval/controls")
    assert not os.path.samefile("/proc/1/ns/mnt", "/proc/self/ns/mnt")
    run("mount", "-t", "tmpfs", "-o", "size=1m", "agos-box-300ms", "mountpoint")
    with tempfile.NamedTemporaryFile(dir="/tmp", prefix="agos-box-") as f:
        print(f.name, flush=True)
        assert select.select([sys.stdin], [], [], 30)[0]
        began = float(sys.stdin.readline())
        time.sleep(max(0, began + .300 - clock()))
    print(round(1000 * (clock() - began), 2), flush=True)
    os._exit(0)


def detached():
    cmd = script()
    with survivor("sshd-session") as pid:
        rows = left(current(cmd))
        check("detached and renamed", has([r for r in rows if not r.startswith("process sshd-session")], pid), has(rows, pid))
    with survivor("same-name"):
        before = current(cmd)
    with survivor("same-name") as pid:
        now = current(cmd)
        def by_name(rows):
            return Counter(r.split("\t")[0] for r in rows)
        check("same name in before", bool((by_name(now) - by_name(before))["process same-name"]),
              has(Counter(now) - Counter(before), pid))
    Path("mountpoint").mkdir(exist_ok=True)
    helper = ["sudo", "unshare", "--mount", "--propagation", "private", "python3", "-IS", __file__, "expire"]
    with survivor("short") as pid, subprocess.Popen(helper, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as child:
        path = child.stdout.readline().strip()
        assert path.startswith("/tmp/agos-box-")
        run("agos", "box", "run", "--", "true", cwd=here / "app")
        run("agos", "box", "rm", cwd=here / "app")
        print(clock(), file=child.stdin, flush=True)
        os.kill(pid, signal.SIGUSR1)
        now = left(current(cmd))
        # A later list would lose it. Only the control takes that second list.
        elapsed = float(child.stdout.readline())
        assert child.wait(5) == 0
        print("file removed and mount owner exiting at", elapsed, "ms", flush=True)
        time.sleep(.35)
        late = left(current(cmd))
        check("300 ms process", has(late, pid), has(now, pid))
        check("300 ms file", "file " + path in late, "file " + path in now)
        mount = "mount agos-box-300ms " + str(Path("mountpoint").resolve()) + " tmpfs"
        check("300 ms mount", mount in late, mount in now)


def hold():
    # Stop a real guard command and its worker so both span the list. Never touch a person's session.
    code = runpy.run_path(str(here / "processes.py"))
    def children(p):
        return map(int, Path(f"/proc/{p}/task/{p}/children").read_text().split())

    until = clock() + 24
    while clock() < until:
        if Path("/run/agos-guard/keys/agent").stat().st_size:
            for leader in code["sessions"]("/run/systemd/sessions"):
                with contextlib.suppress(ProcessLookupError, FileNotFoundError):
                    for worker in children(leader):
                        for command in children(worker):
                            task = code["task"](command)
                            if task.uid < 1000 or task.name != "bash":
                                continue
                            os.kill(command, signal.SIGSTOP)
                            try:
                                os.kill(worker, signal.SIGSTOP)
                                try:
                                    print(worker, command, flush=True)
                                    if select.select([sys.stdin], [], [], 4)[0]:
                                        sys.stdin.readline()
                                    return
                                finally:
                                    os.kill(worker, signal.SIGCONT)
                            finally:
                                os.kill(command, signal.SIGCONT)
        time.sleep(.002)
    raise TimeoutError("no guard login")


@contextlib.contextmanager
def overlap():
    with subprocess.Popen(["sudo", "python3", "-IS", __file__, "hold"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as helper:
        ids = set(map(int, helper.stdout.readline().split()))
        assert len(ids) == 2
        try:
            yield ids
        finally:
            helper.stdin.write(b"done\n")
            helper.stdin.flush()
            assert helper.wait(5) == 0
    # Use separate looks of the running trial.
    time.sleep(1)


def guard_logins():
    cmd = script(observe=True)
    costs = []
    with survivor("sshd-session") as pid, overlap():
        rows = left(current(cmd))
        check("survivor during a look", has([r for r in rows if not r.startswith("process sshd-session")], pid), has(rows, pid))
    for i in range(10):
        assert trial.exists()
        with overlap() as ids:
            rows = left(current(cmd))
            actual, broad, missing, cost = json.loads(Path("proof").read_text())
            actual, broad = set(actual), set(broad)
            costs.append(cost)
            if i == 0:
                check("missing logind", not ids <= broad, all(has(missing, p) for p in ids))
                old = current(script(old=True))
                check("guard alone", "process sshd-session" not in old, not rows)
            if rows or not ids <= actual:
                print("Unexpected kinds", dict(Counter(r.split(" ")[0] for r in rows)), "verified", len(ids & actual), flush=True)
                raise AssertionError("guard alone")
    print("PASS 10 guard logins, worker and command, zero left in every full list", flush=True)
    report("logind during a guard login", costs)


def report(label, values):
    print(label, len(values), "median p95 max ms", *(round(x, 2) for x in
          (statistics.median(values), sorted(values)[math.ceil(.95 * len(values)) - 1], max(values))), flush=True)


def measured(command, lifetime=None):
    # Start the clock at the same point for every list, including the rejected version.
    deleted = []
    def remove():
        deleted.append(1000 * (clock() - began))
        path.unlink()
        deleted.append(1000 * (clock() - began))

    if lifetime is not None:
        path = Path("/tmp") / ("agos-box-window-" + str(os.getpid()))
        path.touch(exist_ok=False)
        timer = threading.Timer(lifetime / 1000, remove)
    began, wall = clock(), time.time()
    if lifetime is not None:
        timer.start()
    try:
        done = subprocess.run(command, capture_output=True, check=True, timeout=30)
        elapsed = 1000 * (clock() - began)
    finally:
        if lifetime is not None:
            timer.join()
    assert done.stdout
    marks = {"total": elapsed}
    for line in done.stderr.decode().splitlines():
        if line.startswith(("cat ", "find ")):
            what, when = line.rsplit(" ", 1)
            marks[what] = 1000 * (float(when) - wall)
    assert 0 < marks["cat start"] < marks["cat end"] < elapsed
    if lifetime is not None:
        assert len(deleted) == 2
        marks["deleted"] = deleted
        marks["seen"] = "file " + str(path) in done.stdout.decode().splitlines()
    return marks


def window(commands, samples):
    # All twelve sets use the same deadline, halfway between the two measured medians.
    end = statistics.median(samples["old"]["find end"])
    start = statistics.median(samples["rejected"]["find start"])
    assert end < start, (end, start)
    lifetime = (end + start) / 2
    print("file lifetime ms", round(lifetime, 2), flush=True)
    hits = Counter()
    proved = 0
    sets = 12
    for turn in range(sets):
        assert trial.exists()
        rows = {side: measured(commands[side], lifetime) for side in order(turn)}
        for side, row in rows.items():
            hits[side] += row["seen"]
        # Bracket unlink itself. A timer that ran late cannot prove the regression.
        old, bad, new = (rows[k] for k in ("old", "rejected", "new"))
        between = all(old["find end"] < r["deleted"][0] <= r["deleted"][1] < bad["find start"] for r in rows.values())
        if between and old["seen"] and not bad["seen"] and new["seen"]:
            proved += 1
        print("window", turn + 1, *(f'{k} {r["find start"]:.3f}-{r["find end"]:.3f} '
                                    f'deleted {r["deleted"][0]:.3f}-{r["deleted"][1]:.3f} seen {r["seen"]}'
                                    for k, r in rows.items()), "between", between, flush=True)
    print("window all", sets, "sets", dict(hits), "strictly proved", proved, flush=True)
    # Even the original walk can miss. Count every set and require a gap of at least half the sets.
    assert proved
    check("file in the missed interval", hits["old"] - hits["rejected"] < sets // 2, hits["new"] >= hits["old"])


def order(turn):
    sides = ["old", "rejected", "new"]
    n = turn % 3
    sides = sides[n:] + sides[:n]
    return sides if turn % 2 else sides[::-1]


def times():
    # Balanced order, all samples, with the trial running freely.
    for kind in ("all", "things"):
        commands = {s: script(old=s == "old", rejected=s == "rejected", kind=kind, marks=True) for s in order(0)}
        steps = ["total", "cat start", "cat end"]
        if kind == "all":
            steps += ["find start", "find end"]
        samples = {s: {step: [] for step in steps} for s in commands}
        for turn in range(30):
            for side in order(turn):
                assert trial.exists()
                marks = measured(commands[side])
                if kind == "all":
                    assert 0 < marks["find start"] < marks["find end"] < marks["total"]
                for step in steps:
                    samples[side][step].append(marks[step])
        for name, times in samples.items():
            for step, values in times.items():
                report(kind + " " + name + " " + step, values)
        if kind == "all":
            window(commands, samples)


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode.isdecimal():
        observed()
    elif mode == "host":
        host(sys.argv[2], Path(sys.argv[3]))
    elif mode in ("watch", "run"):
        removed(mode, int(sys.argv[2]))
    else:
        {"expire": expire, "hold": hold, "detached": detached, "guard": guard_logins, "times": times}[mode]()
