"""Run with python3 -IS eval/test_processes.py. No VM or root needed."""
from collections import Counter
import os
from pathlib import Path
import random
import runpy
import select
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


code = runpy.run_path(str(Path(__file__).with_name("processes.py")))
Task, guard, sessions, lines = (code[name] for name in ("Task", "guard", "sessions", "lines"))
login = "/nix/store/openssh/libexec/sshd-session"
sshd = Task(1, 10, 0, 0, "sshd", "/nix/store/openssh/bin/sshd", "/system.slice/sshd.service", (1, 1))
monitor = Task(2, 20, 0, 0, "sshd-session", login, "", (1, 2))
worker = Task(3, 30, 1000, 1000, "sshd-session", login, "", (1, 2))
command = Task(4, 33, 1000, 1000, "bash", "/bin/bash", "", (1, 3))
tree = {2: sshd, 3: monitor, 4: worker, 5: command, 6: command._replace(parent=5)}


class Processes(unittest.TestCase):
    def test_parallel_lists(self):
        # Hold ps or Python until BOTH walks have begun. Neither may gate a walk.
        source = Path(__file__).with_name("box.blood").read_text()
        trace = source.split('const TRACE: str = r#"', 1)[1].split('"#', 1)[0]
        script = r"""
set -o pipefail
kind=all scanner=probe.py reader=networks others="{}"
observer=$PPID
export observer
sudo() { "$@"; }
ps() {
    if [[ $broken == slow-ps ]]; then read -r -t 2 -N 2 -u "$READ" walks || return 1; fi
    echo "$observer 1 1000 eval"
    echo "9000000 1 1001 vanished"
    [[ $broken != ps ]]
}
cat() {
    if (($# == 0)); then command cat; return; fi
    printf m >&9
    echo "agos-box-test /mnt tmpfs"
    [[ $broken != cat ]]
}
find() { printf f >&9; echo /tmp/remnant; [[ $broken != find ]]; }
networks() {
    [[ $* == "networks /proc" ]] || return 3
    echo scan >>calls
    echo "1000 123"
    case $broken in
        networks) return 1 ;;
        noisy) echo "I/O error" >&2; return 1 ;;
        once) [[ $(<calls) != scan ]] ;;
    esac
}
ss() { [[ $broken != ss ]]; }
ls() {
    if [[ $broken == grep ]]; then echo "ls: gone: No such file or directory" >&2; return 2; fi
    [[ $broken != ls ]] || return 1
    if [[ $1 != -d ]]; then echo netns-kept; fi
}
grep() { if [[ $broken == grep && $1 == -qvE ]]; then return 2; fi; command grep "$@"; }
export -f ps cat find networks ss ls grep
"""
        with tempfile.TemporaryDirectory() as folder:
            probe = Path(folder) / "probe.py"
            probe.write_text("""import os, select, runpy
fd = int(os.environ["READ"])
if not os.environ["broken"]:
    for _ in range(2):
        assert select.select([fd], [], [], 2)[0], "a walk waited for Python"
        os.read(fd, 1)
runpy.run_path(os.environ["SCANNER"], run_name="__main__")
""")
            for broken in ("", "slow-ps", "ps", "cat", "find", "networks", "ss", "ls", "once", "noisy", "grep"):
                calls = Path(folder) / "calls"
                calls.write_text("")
                read, write = os.pipe()
                with os.fdopen(read, "rb"), os.fdopen(write, "wb"):
                    env = dict(os.environ, PATH=str(Path(sys.executable).parent) + ":" + os.environ["PATH"],
                               SCANNER=str(Path(__file__).with_name("processes.py").resolve()), READ=str(read), broken=broken)
                    done = subprocess.run(["bash", "-c", f"exec 9>&{write}\n" + script + trace], env=env,
                                          pass_fds=(read, write), cwd=folder, capture_output=True, timeout=8)
                with self.subTest(broken=broken):
                    if broken not in ("", "slow-ps"):
                        self.assertNotEqual(done.returncode, 0, broken)
                        self.assertIn(b"trace failed", done.stderr)
                        self.assertEqual(done.stdout, b"")
                        tool = "networks" if broken in ("once", "noisy") else broken
                        if tool == "networks":
                            # ps can still be waiting when the only owner of a namespace exits.
                            self.assertEqual(calls.read_text(), "scan\n")
                        self.assertIn(f"{tool} ended with {2 if tool == 'grep' else 1}".encode(), done.stderr)
                    else:
                        self.assertEqual(done.returncode, 0, done.stderr)
                        self.assertIn(b"file /tmp/remnant\n", done.stdout)
                        self.assertIn(b"mount agos-box-test /mnt tmpfs\n", done.stdout)
                        self.assertIn(b"process vanished\t", done.stdout)
                        self.assertIn(b"network 123\n", done.stdout)
                        self.assertIn(b"network netns-kept\n", done.stdout)

    def test_guard(self):
        with tempfile.TemporaryDirectory() as folder:
            session = Path(folder) / "7"
            for address in ("198.51.100.2", "2001:db8:a905::2", "192.0.2.1", ""):
                session.write_text(f"LEADER=3\nREMOTE_HOST={address}\nSERVICE=sshd\n")
                wanted = {4, 5} if address in ("198.51.100.2", "2001:db8:a905::2") else set()
                self.assertEqual(guard(tree, sessions(folder), tree), wanted)
            session.write_text("LEADER=4\nREMOTE_HOST=198.51.100.2\n")
            self.assertFalse(guard(tree, sessions(folder), tree))
            session.unlink()
            self.assertFalse(guard(tree, sessions(folder), tree))

    def test_only_the_system_server(self):
        for pid, fake in [(2, sshd._replace(group="/user.slice/sshd.service")),
                          (2, sshd._replace(parent=7)), (2, sshd._replace(uid=1000)),
                          (3, monitor._replace(real=1000)), (3, monitor._replace(exe="")),
                          (4, worker._replace(exe="/tmp/sshd-session"))]:
            other = {**tree, pid: fake}
            self.assertFalse(guard(other, {3}, other))

    def test_missing_replaced_or_reparented(self):
        for pid in (2, 3, 4, 5):
            again = tree.copy()
            old = again.pop(pid)
            want = {4} if pid == 5 else set()
            self.assertEqual(guard(tree, {3}, again), want)
            for changed in (old._replace(parent=8), old._replace(start=99), old._replace(image=(2, 4)),
                            old._replace(image=None)):
                self.assertEqual(guard(tree, {3}, {**again, pid: changed}), want)

    def test_identity(self):
        # The eval (50), its login and its commands do not count. A namesake does.
        ps = {**tree, 50: command, 51: command._replace(parent=50)}
        old = list(lines(ps, 50, "boot", set()))
        self.assertEqual(len(old), 2)
        self.assertEqual(list(lines(ps, 50, "boot", set())), old)
        for current, boot in [(ps, "next"), ({**ps, 5: command._replace(name="new")}, "boot"),
                              ({**ps, 5: command._replace(start=99)}, "boot"),
                              ({**ps, 5: command._replace(image=(2, 3))}, "boot"),
                              ({**ps, 5: command._replace(image=(1, 4))}, "boot"),
                              ({**ps, 7: command}, "boot")]:
            self.assertTrue(set(lines(current, 50, boot, set())) - set(old))
        unreadable = {**ps, 5: command._replace(image=None)}
        first = set(lines(unreadable, 50, "boot", set()))
        self.assertEqual(len(set(lines(unreadable, 50, "boot", set())) - first), 1)
        with self.assertRaises(ValueError):
            list(lines(ps, 99, "boot", set()))

    def test_exec(self):
        # Set the name explicitly. Some executables change it themselves at startup.
        with tempfile.TemporaryDirectory() as folder:
            here = Path(folder)
            program = here / "stay"
            shutil.copy(shutil.which("bash"), program)
            script = 'echo ready; read -r line; exec "$1" -IS -c "$2"'
            replacement = 'from pathlib import Path; Path("/proc/self/comm").write_text("stay"); print("now", flush=True); input()'
            with subprocess.Popen([program, "-c", script, "bash", program, replacement],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                try:
                    def read(word):
                        self.assertTrue(select.select([child.stdout], [], [], 5)[0])
                        self.assertEqual(child.stdout.readline(), word)
                        return code["task"](child.pid)._replace(uid=1000, parent=1)
                    first = read(b"ready\n")
                    # Replacing the file leaves the running image intact until exec.
                    (here / "next").symlink_to(sys.executable)
                    (here / "next").replace(program)
                    self.assertEqual(code["task"](child.pid).image, first.image)
                    child.stdin.write(b"go\n")
                    child.stdin.flush()
                    second = read(b"now\n")
                    self.assertEqual((first.name, first.start), (second.name, second.start))
                    self.assertIsNotNone(first.image)
                    self.assertIsNotNone(second.image)
                    self.assertNotEqual(first.image, second.image)
                    def one(task):
                        return list(lines({50: command, 60: task}, 50, "boot", set()))
                    self.assertNotEqual(one(first), one(second))
                finally:
                    child.kill()

    def test_incomplete_read(self):
        first = code["initial"]
        rows = [b"50 1 1000 eval", b"61 1 1001 shell"]
        for error in (PermissionError, ProcessLookupError, FileNotFoundError):
            with patch.dict(first.__globals__, task=Mock(side_effect=error)):
                ps = first(rows)
            self.assertIsNone(ps[61].image)
            self.assertEqual(len(list(lines(ps, 50, "boot", set()))), 1)
        with self.assertRaises(ValueError):
            first(rows + rows)

    def test_zombie(self):
        with subprocess.Popen([sys.executable, "-IS", "-c", "pass"]) as child:
            os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOWAIT)
            row = code["task"](child.pid)
            self.assertIsNone(row.image)
            ps = {50: command, 61: row._replace(uid=1001, parent=1)}
            self.assertEqual(len(list(lines(ps, 50, "boot", set()))), 1)

    def test_old_rule(self):
        # Run the actual name rule (still used after a reboot) on the same two forests.
        source = Path(__file__).with_name("box.blood").read_text()
        awk = source.split("others='\n", 1)[1].split("}'", 1)[0] + "}"
        def both(ps, exempt):
            table = "".join(f"{pid} {t.parent} {t.uid} {t.name}\n" for pid, t in ps.items())
            old = subprocess.check_output(["awk", "-v", "me=50", awk], input=table, text=True)
            first = code["initial"]
            with patch.dict(first.__globals__, task=ps.__getitem__):
                seen = first(table.encode().splitlines())
            return Counter(old.splitlines()), Counter(lines(seen, 50, "boot", exempt))

        rng = random.Random(80)
        for turn in range(64):
            before = {50: command._replace(parent=1)}
            after = before.copy()
            for root in range(100, 612, 8):
                for pid in range(root, root + 8):
                    parent = rng.choice([1, 50, *range(root, pid)])
                    row = command._replace(parent=parent, uid=rng.choice([0, 999, 1000, 1001, 65534]),
                                           name=rng.choice(["bash", "podman pause", "sshd-session", "sleep"]))
                    if rng.randrange(4):
                        before[pid] = row
                    if rng.randrange(4):
                        after[pid] = rng.choice([row, row._replace(start=100), row._replace(uid=1001),
                                                 row._replace(parent=1), row._replace(name="new"),
                                                 row._replace(image=(5, 9)), row._replace(image=None)])
            after.update(tree)
            exempt = guard(after, {3}, after if turn % 2 else {})
            self.assertEqual(exempt, {4, 5} if turn % 2 else set())
            was, saved = both(before, set())
            now_old, now = both(after, exempt)
            found = Counter(line.split("\t")[0] for line in (now - saved).elements())
            allowed = Counter("process " + after[p].name for p in exempt)
            self.assertFalse(now_old - was - allowed - found, turn)


if __name__ == "__main__":
    unittest.main()
