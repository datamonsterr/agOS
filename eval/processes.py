"""The process part of the box trace, except across a power cut (G8)."""
from collections import namedtuple
import os
import sys
import time


Task = namedtuple("Task", "parent start real uid name exe group image")
PEERS = {"198.51.100.2", "2001:db8:a905::2"}  # THERE and THERE6 of agos-guard


def task(pid):
    # Bind all the reads to one process. It may end between any two.
    directory = os.open(f"/proc/{pid}", os.O_RDONLY | os.O_DIRECTORY)
    try:
        def read(name):
            # Both stat and the Uid line of status fit in the first page.
            fd = os.open(name, os.O_RDONLY, dir_fd=directory)
            try:
                return os.read(fd, 4096).decode(errors="replace")
            finally:
                os.close(fd)

        stat = read("stat")
        fields = stat[stat.rindex(")") + 2:].split()
        name = stat[stat.index("(") + 1:stat.rindex(")")]
        parent, start = int(fields[1]), int(fields[19])
        real, uid = map(int, read("status").split("\nUid:", 1)[1].splitlines()[0].split()[:2])
        exe = group = ""
        image = None
        try:
            if uid >= 1000 or name in ("sshd", "sshd-session"):
                # Follow the proc link itself. Its target can be unlinked, or in another mount namespace.
                info = os.stat("exe", dir_fd=directory)
                image = (info.st_dev, info.st_ino)
            if name in ("sshd", "sshd-session"):
                exe = os.readlink("exe", dir_fd=directory)
                if parent == 1:
                    group = read("cgroup").strip().split("::")[-1]
        except OSError:
            pass  # No proof. It counts.
        return Task(parent, start, real, uid, name, exe, group, image)
    finally:
        os.close(directory)


def snapshot(pids):
    ps = {}
    for pid in pids:
        try:
            ps[pid] = task(pid)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
    return ps


def initial(rows):
    # Use the same ps reading as the name rule, including its effective UID and parent.
    # A task that exits before Python starts is still in this reading. Never drop it.
    ps = {}
    for line in rows:
        pid, parent, uid, *words = line.split()
        pid = int(pid)
        if pid in ps:
            raise ValueError("duplicate PID in ps")
        ps[pid] = Task(int(parent), 0, None, int(uid), os.fsdecode(b" ".join(words)), "", "", None)
    wanted = (p for p, t in ps.items() if t.uid >= 1000 or t.name in ("sshd", "sshd-session"))
    for pid, now in snapshot(wanted).items():
        first = ps[pid]
        if (first.parent, first.uid, first.name) == (now.parent, now.uid, now.name):
            ps[pid] = now
    return ps


def sessions(folder):
    leaders = set()
    try:
        names = os.listdir(folder)
    except OSError:
        return leaders
    for name in names:
        if name.isalnum():
            try:
                with open(os.path.join(folder, name), errors="replace") as f:
                    data = dict(line.rstrip().split("=", 1) for line in f if "=" in line)
                if data.get("REMOTE_HOST", "").strip('"') in PEERS:
                    leaders.add(int(data["LEADER"]))
            except (OSError, KeyError, ValueError):
                continue
    return leaders


def guard(ps, leaders, again):
    """Only a login from the guard's network, and only its worker and direct command."""
    if not leaders:
        return set()

    def same(pid):
        return pid in ps and ps[pid].image is not None and ps[pid] == again.get(pid)

    workers = set()
    for pid, worker in ps.items():
        if worker.parent not in leaders or worker.uid < 1000 or not same(pid) or not same(worker.parent):
            continue
        monitor = ps[worker.parent]
        if monitor.real or monitor.uid or not monitor.exe.endswith("/sshd-session") or worker.exe != monitor.exe:
            continue
        if same(monitor.parent):
            server = ps[monitor.parent]
            if (server.parent == 1 and server.real == server.uid == 0 and server.exe.endswith("/sshd")
                    and server.group == "/system.slice/sshd.service"):
                workers.add(pid)
    return workers | {pid for pid, row in ps.items() if row.parent in workers and same(pid)}


def ancestors(ps, me):
    ours = set()
    p = me
    while p in ps and p > 1:
        ours.add(p)
        p = ps[p].parent
    return ours


def lines(ps, me, boot, exempt):
    if me not in ps or not boot:
        raise ValueError("no eval or boot in the trace")
    ours = ancestors(ps, me)
    for pid, row in ps.items():
        if row.uid < 1000 or pid in ours or pid in exempt:
            continue
        p = row.parent
        while p in ps and p > 1 and p != me:
            p = ps[p].parent
        if p != me:
            # exec keeps the start tick. Keep the current name too, even for the same interpreter.
            # Without an image (e.g. a zombie), only this observation is known, never a match.
            image = "%d:%d" % row.image if row.image is not None else f"unknown-{time.monotonic_ns()}"
            label = "process " + row.name
            yield f"{label}\t{boot}:{pid}:{row.start}:{image}"


def evidence(ps, me):
    ours = ancestors(ps, me)
    if not any(p not in ours and row.uid >= 1000 and row.name == "sshd-session" for p, row in ps.items()):
        return set(), {}
    if not os.path.isdir("/run/agos-guard/locks"):
        return set(), {}
    leaders = sessions("/run/systemd/sessions")
    if not leaders:
        return set(), {}
    workers = {p for p, row in ps.items() if row.parent in leaders}
    again = snapshot(leaders | workers | {ps[p].parent for p in leaders if p in ps} |
                     {p for p, row in ps.items() if row.parent in workers})
    return leaders, again


def trace(me):
    ps = initial(sys.stdin.buffer)
    leaders, again = evidence(ps, me)
    with open("/proc/sys/kernel/random/boot_id") as f:
        boot = f.read().strip()
    for line in lines(ps, me, boot, guard(ps, leaders, again)):
        print(line)


if __name__ == "__main__":
    trace(int(sys.argv[1]))
