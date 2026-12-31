"""Exercise agos-home with disposable home folders. Use --time on the host for speed limits."""
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest


class Home(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "me"
        self.home.mkdir()
        self.state = self.home / ".local/state/agos/home"
        self.empty = self.system()

    def system(self, *files):
        root = Path(tempfile.mkdtemp(dir=self.root))
        for path in files:
            dest = root / "home/files" / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.touch()
        return root

    def start(self, system, mode="link"):
        return subprocess.Popen([*command, mode, system], env=dict(os.environ, HOME=str(self.home)),
                                stderr=subprocess.PIPE, text=True)

    def apply(self, system, mode="link", success=True):
        proc = self.start(system, mode)
        _, error = proc.communicate(timeout=10)
        if success is not None:
            self.assertEqual(proc.returncode == 0, success, error)
        return error

    def test_blocked_removal_is_retried(self):
        self.apply(self.system("a/b"))
        a, away = self.home / "a", self.home / "away"
        a.rename(away)
        a.symlink_to(away)
        self.assertIn("a", self.apply(self.empty, success=None))
        self.assertTrue((away / "b").is_symlink())
        a.unlink()
        away.rename(a)
        self.apply(self.empty)
        self.assertFalse((a / "b").is_symlink())

    def test_restore_precedes_shorter_list(self):
        self.apply(self.system("a", "b"))
        (self.home / "a").unlink()
        self.state.parent.chmod(0o500)
        try:
            self.apply(self.system("a"), success=False)
            self.assertTrue((self.home / "a").is_symlink())
            self.assertIn("b", self.state.read_text().splitlines())
        finally:
            self.state.parent.chmod(0o700)

    def interrupt(self, event, wanted=""):
        # Run the real linker and intervene at the exact syscall.
        return subprocess.run([sys.executable, "-IS", "-c", """
import errno, os, runpy, sys
event = sys.argv[2]
def intervene(operation, args):
    if operation == "os.rename" and args[1] == ".local/state/agos/home" and event == "full":
        raise OSError(errno.ENOSPC, "disk full", args[1])
    if operation in ("os.rename", "os.remove") and args[0] == "doc" and event in ("save", "twice"):
        with open("edit", "w") as f:
            f.write("saved")
        os.replace("edit", "doc")
    elif operation == "os.link" and event == "twice":
        with open("doc", "w") as f:
            f.write("newer")
    elif operation == "os.remove" and event == "cut":
        os._exit(77)
sys.addaudithook(intervene)
runpy.run_path(os.environ["HOME_LINKS"])
""", "link", event], input=wanted, cwd=self.home, text=True, capture_output=True, timeout=10)

    def test_full_disk_before_new_links_and_after_restore(self):
        self.apply(self.system("a", "b"))
        a, b = self.home / "a", self.home / "b"
        for wanted in ("c", "a"):
            if wanted == "a":
                a.unlink()
            result = self.interrupt("full", wanted)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("disk full", result.stderr)
            self.assertTrue(a.is_symlink())
            self.assertFalse((self.home / "c").is_symlink())
            self.assertEqual(b.is_symlink(), wanted == "c")
            self.assertIn("b", self.state.read_text().splitlines())

    def test_save_or_cut_during_removal(self):
        for event in ("save", "twice", "cut"):
            with self.subTest(event=event):
                self.apply(self.system("doc"))
                out = self.interrupt(event)
                doc = self.home / "doc"
                if event == "cut":
                    self.assertEqual(out.returncode, 77, out.stderr)
                    self.apply(self.empty)
                    self.assertFalse(any(p.is_symlink() for p in self.home.rglob("*")))
                else:
                    self.assertEqual(doc.read_text(), "newer" if event == "twice" else "saved")
                    if event == "twice":
                        saved = [p for p in self.state.parent.iterdir() if p.read_text() == "saved"]
                        self.assertEqual(len(saved), 1)
                        self.assertIn(saved[0].name, out.stderr)
                    doc.unlink()

    def test_foreign_list(self):
        self.state.parent.mkdir(parents=True)
        for text in (b"mine\n", b"\xff\n"):
            self.state.write_bytes(text)
            for mode in ("check", "link"):
                self.assertIn("move", self.apply(self.empty, mode).lower())
                self.assertIn("move", self.apply(self.system("a"), mode, False).lower())
            self.assertEqual(self.state.read_bytes(), text)
            self.assertFalse((self.home / "a").is_symlink())
        self.state.chmod(0)
        self.assertIn("move", self.apply(self.empty).lower())
        self.assertIn("move", self.apply(self.system("a"), "check", False).lower())

    def test_state_behind_a_link(self):
        self.apply(self.system("a"))
        folder = self.home / ".local"
        folder.rename(self.home / "away")
        folder.symlink_to("away")
        self.assertIn(".local", self.apply(self.system("b"), success=False))
        self.assertTrue((self.home / "a").is_symlink())
        self.assertFalse((self.home / "b").is_symlink())
        self.assertIn("move", self.apply(self.empty).lower())
        folder.unlink()
        (self.home / "away").rename(folder)
        self.apply(self.system("b"))
        self.assertFalse((self.home / "a").is_symlink())
        self.assertTrue((self.home / "b").is_symlink())

    def test_foreign_folders_stay(self):
        (self.home / "pre").mkdir()
        self.apply(self.system("pre/x", "made/nested/x"))
        (self.home / "made/mine").mkdir()
        error = self.apply(self.system("pre", "made"), "check", False)
        self.assertIn("pre", error)
        self.assertIn("made", error)
        self.apply(self.empty)
        self.assertTrue((self.home / "pre").is_dir())
        self.assertTrue((self.home / "made/mine").is_dir())

    def test_names_and_link_targets_are_literal(self):
        name = '-d/雪 *?[] " \\  '
        file = self.home / name
        profile = self.system(name)
        self.apply(profile)
        target = os.readlink(file)
        self.assertEqual(target, "/run/current-system/home/files/" + name)
        file.unlink()
        file.symlink_to(target + "\n")
        self.assertIn(name, self.apply(profile, "check", False))
        self.apply(self.empty)
        self.assertEqual(os.readlink(file), target + "\n")

    def test_target_chosen_under_the_lock(self):
        current = self.root / "current"
        current.symlink_to(self.system("before"))
        lock = os.open(self.home, os.O_RDONLY)
        fcntl.flock(lock, fcntl.LOCK_EX)
        calls = [self.start(current) for _ in range(2)]
        try:
            time.sleep(0.15)
            waiting = all(p.poll() is None for p in calls)
            current.unlink()
            current.symlink_to(self.system("after"))
        finally:
            os.close(lock)
            errors = [p.communicate(timeout=10)[1] for p in calls]
        self.assertTrue(waiting)
        self.assertEqual([p.returncode for p in calls], [0, 0], errors)
        self.assertTrue((self.home / "after").is_symlink())
        self.assertFalse((self.home / "before").is_symlink())

    def test_many_files(self):
        for pattern in ("folder/file{}", "folder{}/file"):
            paths = [pattern.format(i) for i in range(200)]
            system = self.system(*paths)
            times = []
            for target, mode in ((system, "link"), (system, "check"), (self.empty, "link")):
                start = time.monotonic()
                self.apply(target, mode)
                times.append((time.monotonic() - start) * 1000)
                self.assertTrue(all((self.home / p).is_symlink() == (target == system) for p in paths))
            print("200 files", pattern, "add %.1f ms, check %.1f ms, remove %.1f ms" % tuple(times), flush=True)
            if measure:
                with self.subTest(pattern=pattern):
                    self.assertTrue(all(t <= limit for t, limit in zip(times, (300, 50, 300))), times)


measure = sys.argv[1:2] == ["--time"]
command = sys.argv[2 if measure else 1:] or ["agos-home"]
unittest.main(argv=[sys.argv[0]], verbosity=2)
