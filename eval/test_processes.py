"""Run with python3 -IS eval/test_processes.py. No VM or root needed."""
from pathlib import Path
import runpy
import tempfile
import unittest


code = runpy.run_path(str(Path(__file__).with_name("processes.py")))
Task, guard, sessions, lines = (code[name] for name in ("Task", "guard", "sessions", "lines"))
login = "/nix/store/openssh/libexec/sshd-session"
sshd = Task(1, 10, 0, 0, "sshd", "/nix/store/openssh/bin/sshd", "/system.slice/sshd.service")
monitor = Task(2, 20, 0, 0, "sshd-session", login, "")
worker = Task(3, 30, 1000, 1000, "sshd-session", login, "")
command = Task(4, 33, 1000, 1000, "bash", "/bin/bash", "")
tree = {2: sshd, 3: monitor, 4: worker, 5: command, 6: command._replace(parent=5)}


class Processes(unittest.TestCase):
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
            for changed in (old._replace(parent=8), old._replace(start=99)):
                self.assertEqual(guard(tree, {3}, {**again, pid: changed}), want)

    def test_identity(self):
        # The eval (50), its login and its commands do not count. A namesake does.
        ps = {**tree, 50: command, 51: command._replace(parent=50)}
        old = list(lines(ps, 50, "boot", set(), []))
        self.assertEqual(len(old), 2)
        self.assertEqual(list(lines({**ps, 5: command._replace(name="new")}, 50, "boot", set(), old)), old)
        for current, boot in [(ps, "next"), ({**ps, 5: command._replace(start=99)}, "boot"),
                              ({**ps, 7: command}, "boot")]:
            self.assertTrue(set(lines(current, 50, boot, set(), old)) - set(old))
        with self.assertRaises(ValueError):
            list(lines(ps, 99, "boot", set(), []))


if __name__ == "__main__":
    unittest.main()
