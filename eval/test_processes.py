"""Run with python3 -IS eval/test_processes.py. No VM or root needed."""
from collections import Counter
import contextlib
import io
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
    def test_no_login_work_in_front_of_the_other_lists(self):
        trace = code["trace"]
        me = 50
        # The eval's SSH worker is not a candidate. Another login needs both readings.
        login = {**tree, me: command}
        for other in (False, True):
            ps = {**login, 7: worker} if other else login
            order = []
            def capture(pids):
                order.append("processes")
                return ps

            def record(name, result):
                def call(*args):
                    order.append(name)
                    return result
                return call

            system = Mock(wraps=os)
            system.path.isdir.return_value = True
            system.posix_spawnp.side_effect = record("start lists", 88)
            system.waitpid.side_effect = record("end lists", (88, 0))
            with patch.dict(trace.__globals__, os=system, snapshot=capture, sessions=record("logind", {3}),
                            guard=record("judge", set())), patch.object(sys, "stdin", io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                trace(me, "all", "list() { :; }")
            expected = ["processes", "start lists"]
            if other:
                expected.extend(["logind", "processes"])
            self.assertEqual(order, expected + ["end lists", "judge"])

    def test_broken_list(self):
        with self.assertRaises(SystemExit) as failed:
            code["trace"](os.getpid(), "all", "list() { return 17; }")
        self.assertEqual(failed.exception.code, 17)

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
        # Two programs with the same kernel name. The echo from cat proves exec has completed.
        with tempfile.TemporaryDirectory() as folder:
            here = Path(folder)
            for tool in ("bash", "cat"):
                (here / tool).mkdir()
                (here / tool / "stay").symlink_to(shutil.which(tool))
            script = 'echo ready; read -r line; exec "$1"'
            with subprocess.Popen([here / "bash/stay", "-c", script, "bash", here / "cat/stay"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                try:
                    def read(word):
                        self.assertTrue(select.select([child.stdout], [], [], 5)[0])
                        self.assertEqual(child.stdout.readline(), word)
                        return code["task"](child.pid)._replace(uid=1000, parent=1)
                    first = read(b"ready\n")
                    child.stdin.write(b"go\nnow\n")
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

    def test_old_rule(self):
        # Run the actual name rule (still used after a reboot) on the same two forests.
        source = Path(__file__).with_name("box.blood").read_text()
        awk = source.split("others='\n", 1)[1].split("}'", 1)[0] + "}"
        def old(ps):
            table = "".join(f"{pid} {t.parent} {t.uid} {t.name}\n" for pid, t in ps.items())
            return Counter(subprocess.check_output(["awk", "-v", "me=50", awk], input=table, text=True).splitlines())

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
            saved = Counter(lines(before, 50, "boot", set()))
            now = Counter(lines(after, 50, "boot", exempt))
            found = Counter(line.split("\t")[0] for line in (now - saved).elements())
            allowed = Counter("process " + after[p].name for p in exempt)
            self.assertFalse(old(after) - old(before) - allowed - found, turn)


if __name__ == "__main__":
    unittest.main()
