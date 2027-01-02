"""The process part of the box trace, except across a power cut (G8)."""
from collections import namedtuple
import os
import sys


Task = namedtuple("Task", "parent start real uid name exe group")
PEERS = {"198.51.100.2", "2001:db8:a905::2"}  # THERE and THERE6 of agos-guard


def task(pid):
    # Bind all the reads to one process. It may end between any two.
    directory = os.open(f"/proc/{pid}", os.O_RDONLY | os.O_DIRECTORY)
    try:
        def read(name):
            with os.fdopen(os.open(name, os.O_RDONLY, dir_fd=directory), errors="replace") as f:
                return f.read()

        stat = read("stat")
        fields = stat[stat.rindex(")") + 2:].split()
        name = stat[stat.index("(") + 1:stat.rindex(")")]
        parent, start = int(fields[1]), int(fields[19])
        real, uid = map(int, read("status").split("\nUid:", 1)[1].splitlines()[0].split()[:2])
        exe = group = ""
        if name in ("sshd", "sshd-session"):
            try:
                exe = os.readlink("exe", dir_fd=directory)
                if parent == 1:
                    group = read("cgroup").strip().split("::")[-1]
            except OSError:
                pass  # No proof. It counts.
        return Task(parent, start, real, uid, name, exe, group)
    finally:
        os.close(directory)


def snapshot(pids):
    ps = {}
    for pid in pids:
        try:
            ps[pid] = task(pid)
        except (FileNotFoundError, ProcessLookupError):
            continue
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
    def same(pid):
        return pid in ps and ps[pid] == again.get(pid)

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


def lines(ps, me, boot, exempt, before):
    if me not in ps or not boot:
        raise ValueError("no eval or boot in the trace")
    # Keep the label for the same boot, PID and start tick, even across a rename.
    labels = {}
    for line in before:
        if line.startswith("process "):
            label, key = line.rstrip("\n").split("\t")
            labels[key] = label
    ours = set()
    p = me
    while p in ps and p > 1:
        ours.add(p)
        p = ps[p].parent
    for pid, row in ps.items():
        if row.uid < 1000 or pid in ours or pid in exempt:
            continue
        p = row.parent
        while p in ps and p > 1 and p != me:
            p = ps[p].parent
        if p != me:
            key = f"{boot}:{pid}:{row.start}"
            label = "process " + " ".join(row.name.split())
            yield labels.get(key, label) + "\t" + key


def trace(me, kind, rest):
    with open("/proc/sys/kernel/random/boot_id") as f:
        boot = f.read().strip()
    enabled = os.path.isdir("/run/agos-guard/locks")
    ps = snapshot(int(p) for p in os.listdir("/proc") if p.isdecimal())
    leaders = sessions("/run/systemd/sessions") if enabled else set()
    # Freeze the evidence before the walk of the files. A missing second reading never erases the first.
    workers = {p for p, row in ps.items() if row.parent in leaders}
    again = snapshot(leaders | workers | {ps[p].parent for p in leaders if p in ps} |
                     {p for p, row in ps.items() if row.parent in workers})
    import subprocess
    subprocess.run(["bash", "-o", "pipefail", "-c", rest + '\nlist "$1"', "bash", kind],
                   stdin=subprocess.DEVNULL, check=True)
    for line in lines(ps, me, boot, guard(ps, leaders, again), sys.stdin):
        print(line)


if __name__ == "__main__":
    trace(int(sys.argv[1]), sys.argv[2], sys.argv[3])
