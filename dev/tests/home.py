"""Exercise agos-home with disposable home folders. Use --time to enforce the speed limits."""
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
        (root / "agos").mkdir()
        (root / "agos/compose").symlink_to(Path("/run/current-system/agos/compose").resolve())
        for path in files:
            dest = root / "home/files" / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.touch()
        if files:
            (root / "agos/home").write_text("\n".join(sorted(files)) + "\n")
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

    def test_check_needs_write_access_only_where_a_link_changes(self):
        locked = self.home / "locked"
        locked.mkdir()
        initial = self.system("locked/current")
        self.apply(initial)
        locked.chmod(0o500)
        try:
            self.apply(initial, "check")
            for profile in (self.empty, self.system("locked/current", "locked/new/file")):
                with self.subTest(profile=profile):
                    proc = self.start(profile, "check")
                    _, error = proc.communicate(timeout=10)
                    self.assertEqual(proc.returncode, 3, error)
                    self.assertIn("locked", error)
                    self.assertIn("agos apply", error)
            self.assertTrue((locked / "current").is_symlink())
        finally:
            locked.chmod(0o700)

    def test_check_refuses_a_read_only_list_folder(self):
        self.state.parent.mkdir(parents=True)
        self.state.parent.chmod(0o500)
        try:
            proc = self.start(self.system("doc"), "check")
            _, error = proc.communicate(timeout=10)
            self.assertEqual(proc.returncode, 3, error)
            self.assertIn(".local/state/agos", error)
            self.assertFalse((self.home / "doc").is_symlink())
        finally:
            self.state.parent.chmod(0o700)

    def test_removal_below_a_regular_file_has_nothing_to_do(self):
        self.apply(self.system("tool/rc"))
        tool = self.home / "tool"
        (tool / "rc").unlink()
        tool.rmdir()
        tool.write_text("mine")
        self.assertEqual(self.apply(self.empty), "")
        self.assertNotIn("tool", self.state.read_text())
        self.assertEqual(tool.read_text(), "mine")

    def test_one_warning_per_blocked_link(self):
        (self.home / "block").write_text("mine")
        message = self.apply(self.system("block/wanted"))
        self.assertEqual(message.count("block/wanted"), 1, message)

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
event = sys.argv.pop()
if event == "sync":
    fsync = os.fsync
    def record(fd):
        print(os.readlink(f"/proc/self/fd/{fd}"), flush=True)
        fsync(fd)
    os.fsync = record
def intervene_at_take(frame, why, arg):
    if why != "call" or frame.f_code.co_name != "take":
        return
    if event == "backup":
        with open("doc.agos-old", "x") as f:
            f.write("personal")
    if event in ("save", "twice", "save-cut"):
        with open("edit", "w") as f:
            f.write("saved")
        os.replace("edit", "doc")
def intervene(operation, args):
    if operation == "os.rename" and args[1] == ".local/state/agos/home":
        if event == "stage-cut":
            os._exit(77)
        if event == "full":
            raise OSError(errno.ENOSPC, "disk full", args[1])
        if event == "sync":
            print("publish", flush=True)
    if operation == "subprocess.Popen" and event == "sync":
        raise AssertionError("the linker must not sync the whole filesystem")
    if operation == "os.rename" and args[0] == "doc" and event == "mount" and os.path.dirname(args[1]):
        raise OSError(errno.EXDEV, "different filesystem", args[1])
    if operation == "os.link" and args[1] == "doc" and event == "save-cut":
        os._exit(77)
    if operation == "os.link" and args[1] == "doc" and event == "twice":
        with open("doc", "w") as f:
            f.write("newer")
    elif operation == "os.remove" and event == "cut":
        os._exit(77)
sys.setprofile(intervene_at_take)
sys.addaudithook(intervene)
runpy.run_path(os.environ["HOME_LINKS"])
""", "link", self.system(*wanted.splitlines()), event], cwd=self.home, env=dict(os.environ, HOME=str(self.home)),
                              text=True, capture_output=True, timeout=10)

    def test_removal_does_not_cross_a_mount(self):
        self.apply(self.system("doc"))
        out = self.interrupt("mount")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertFalse((self.home / "doc").is_symlink())

    def test_syncs_changed_folders_before_forgetting_old_links(self):
        (self.home / "keep").mkdir()
        self.apply(self.system("keep/link"))
        out = self.interrupt("sync", "new/f")
        self.assertEqual(out.returncode, 0, out.stderr)
        steps = out.stdout.splitlines()
        first, last = [i for i, step in enumerate(steps) if step == "publish"]
        self.assertIn(str(self.state.parent), steps[first + 1:last])
        self.assertIn(str(self.home / "keep"), steps[first + 1:last])
        self.assertIn(str(self.state.parent), steps[last + 1:])

    def test_a_cut_after_unlink_still_needs_the_folder_to_reach_disk(self):
        (self.home / "keep").mkdir()
        self.apply(self.system("keep/link"))
        (self.home / "keep/link").unlink()
        out = self.interrupt("sync")
        self.assertEqual(out.returncode, 0, out.stderr)
        steps = out.stdout.splitlines()
        self.assertIn(str(self.home / "keep"), steps[:steps.index("publish")])

    def test_cut_during_save_leaves_a_visible_copy_and_a_warning(self):
        self.apply(self.system("doc"))
        self.assertEqual(self.interrupt("save-cut").returncode, 77)
        message = self.apply(self.empty, success=None)
        self.assertIn("doc.agos-old", message)
        self.assertEqual((self.home / "doc.agos-old").read_text(), "saved")
        self.assertIn("doc", self.state.read_text().splitlines())

    def test_cut_before_the_first_save_is_cleaned_up(self):
        self.assertEqual(self.interrupt("stage-cut", "doc").returncode, 77)
        self.assertFalse((self.home / "doc").is_symlink())
        self.apply(self.empty)
        self.assertEqual(list(self.state.parent.iterdir()), [])

    def test_check_accepts_our_interrupted_removal_inside_a_folder(self):
        self.apply(self.system("tool/rc"))
        self.assertEqual(self.interrupt("cut", "tool").returncode, 77)
        profile = self.system("tool")
        self.apply(profile, "check")
        self.apply(profile)
        self.assertTrue((self.home / "tool").is_symlink())

    def test_personal_files_survive_staging_removal_and_a_cut(self):
        self.state.parent.mkdir(parents=True)
        personal = self.home / "precious"
        personal.write_text("mine")
        trap = self.state.with_name("home.new")
        trap.symlink_to(personal)
        backup = self.home / "doc.agos-old"
        backup.write_text("also mine")
        initial = self.system("doc")
        self.apply(initial)
        self.assertTrue(trap.is_symlink())
        self.assertEqual(personal.read_text(), "mine")
        self.assertEqual(backup.read_text(), "also mine")
        self.assertEqual(self.interrupt("stage-cut", "other").returncode, 77)
        self.apply(initial)
        self.assertEqual(set(self.state.parent.iterdir()), {self.state, trap})
        for mode in ("check", "link"):
            self.assertIn("doc.agos-old", self.apply(self.empty, mode, False))
            self.assertTrue((self.home / "doc").is_symlink())
            self.assertIn("doc", self.state.read_text().splitlines())
        backup.rename(self.home / "safe")
        self.apply(self.empty)
        self.assertFalse((self.home / "doc").is_symlink())
        self.assertTrue(trap.is_symlink())
        self.assertEqual(personal.read_text(), "mine")
        self.assertEqual((self.home / "safe").read_text(), "also mine")

    def test_staging_never_takes_over_a_declared_path(self):
        self.apply(self.system("doc", "doc.agos-old"))
        other = self.home / "doc.agos-old"
        before = other.lstat().st_ino
        self.apply(self.system("doc.agos-old"))
        self.assertFalse((self.home / "doc").is_symlink())
        self.assertEqual(other.lstat().st_ino, before)
        self.assertEqual(os.readlink(other), "/run/current-system/home/files/doc.agos-old")

    def test_a_file_saved_at_the_temporary_name_wins_the_race(self):
        self.apply(self.system("doc"))
        out = self.interrupt("backup")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("doc.agos-old", out.stderr)
        self.assertEqual((self.home / "doc.agos-old").read_text(), "personal")
        self.assertTrue((self.home / "doc").is_symlink())
        self.assertIn("doc", self.state.read_text().splitlines())

    def test_a_full_length_name_can_still_be_removed(self):
        name = "雪" * 85
        self.apply(self.system(name))
        self.apply(self.empty, "check")
        self.apply(self.empty)
        self.assertFalse((self.home / name).is_symlink())

    def test_cut_during_removal_keeps_personal_files(self):
        self.apply(self.system("doc", "other"))
        trap = self.state.with_name("home.new")
        trap.write_text("not a journal")
        backup = self.home / "doc.agos-old"
        backup.write_text("personal")
        self.assertEqual(self.interrupt("cut").returncode, 77)
        message = self.apply(self.empty, success=False)
        self.assertIn("doc.agos-old", message)
        self.assertTrue((self.home / "doc").is_symlink())
        self.assertIn("doc", self.state.read_text().splitlines())
        self.assertEqual(trap.read_text(), "not a journal")
        self.assertEqual(backup.read_text(), "personal")
        self.assertFalse((self.home / "other.agos-old").is_symlink())
        self.assertEqual(set(self.state.parent.iterdir()), {self.state, trap})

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
            self.assertEqual(list(self.state.parent.iterdir()), [self.state])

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
                        saved = [p for p in self.home.iterdir() if p.is_file() and p.read_text() == "saved"]
                        self.assertEqual(len(saved), 1)
                        self.assertIn(saved[0].name, out.stderr)
                        saved[0].rename(self.home / "kept")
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

    def test_invalid_system_or_list_cannot_remove_links_or_escape_home(self):
        self.apply(self.system("doc"))
        broken = self.system("would-be")
        (broken / "agos/home").write_text("../outside\n")
        for target in (broken / "agos/home", broken):
            self.apply(target, success=False)
            self.assertTrue((self.home / "doc").is_symlink())
            self.assertFalse((self.root / "outside").is_symlink())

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
            print("\n--    200 files", pattern, "add %.1f ms, check %.1f ms, remove %.1f ms" % tuple(times), flush=True)
            if measure:
                scale = int(os.environ.get("AGOS_TIME_PERCENT", "100")) / 100
                with self.subTest(pattern=pattern):
                    for t, limit in zip(times, (300, 50, 300)):
                        self.assertLessEqual(t, limit * scale)

    def merge_system(self, merges):
        root = self.system()
        for path, text in merges.items():
            dest = root / "home/merge" / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(text, encoding="utf-8")
        return root

    def link_with_hook(self, profile, hook, *args):
        code = "import os, runpy, sys\n" + hook + """
sys.addaudithook(intervene)
runpy.run_path(os.environ["HOME_LINKS"])
"""
        return subprocess.run([sys.executable, "-IS", "-c", code, "link", profile, *args], cwd=self.home,
                              env=dict(os.environ, HOME=str(self.home)), capture_output=True, text=True, timeout=10)

    def test_h7_first_upgrade_uses_the_new_compose(self):
        # The running release may have no merge command. Check which binary actually ran.
        candidate = self.merge_system({"prefs": '{"theme":"light"}'})
        for mode in ("check", "link"):
            with self.subTest(mode=mode):
                result = subprocess.run([sys.executable, "-IS", "-c", """
import os, runpy, sys
def record(event, args):
    if event == "subprocess.Popen":
        print(args[0])
sys.addaudithook(record)
runpy.run_path(os.environ["HOME_LINKS"])
""", mode, str(candidate)], cwd=self.home, env=dict(os.environ, HOME=str(self.home)),
                                        text=True, input="", capture_output=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.splitlines(), [str(candidate / "agos/compose")])
                self.assertEqual((self.home / "prefs").exists(), mode == "link")

    def test_h7_merge_keeps_other_keys_and_modes(self):
        import json, stat
        target = self.home / ".config/h7.json"
        target.parent.mkdir(parents=True)
        target.write_text('{"other":1.0,"big":12345678901234567890,"exp":1e3,"theme":"dark"}\n', encoding="utf-8")
        target.chmod(0o640)
        new_target = self.home / ".config/h7-new.json"
        system = self.merge_system({
            ".config/h7.json": '{"theme":"light","added":true}',
            ".config/h7-new.json": '{"hello":"world"}',
        })
        self.apply(system)
        raw = target.read_text(encoding="utf-8")
        for tok in ("1.0", "12345678901234567890", "1e3"):
            self.assertIn(tok, raw)
        self.assertEqual(json.loads(raw)["theme"], "light")
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o640)
        self.assertEqual(json.loads(new_target.read_text(encoding="utf-8")), {"hello": "world"})
        self.assertEqual(stat.S_IMODE(new_target.stat().st_mode), 0o600)
        for entry in self.state.parent.iterdir():
            if entry.is_file() and entry.name != "home":
                self.assertEqual(stat.S_IMODE(entry.stat().st_mode), 0o600, entry.name)

    def test_h7_cut_between_steps_is_repaired(self):
        import json
        first = self.merge_system({".config/a.json": '{"k":"v1"}', ".config/b.json": '{"k":"v1"}'})
        second = self.merge_system({".config/a.json": '{"k":"v2"}', ".config/b.json": '{"k":"v2"}'})
        a, b = self.home / ".config/a.json", self.home / ".config/b.json"
        a.parent.mkdir()
        # Four renames: the list, each file, then the shorter list.
        for stop_at in range(1, 5):
            with self.subTest(stop_at=stop_at):
                a.write_text('{"k":"personal"}')
                self.apply(first)
                result = self.link_with_hook(second, """
target = int(sys.argv.pop())
seen = 0
def intervene(op, args):
    global seen
    if op == "os.rename":
        seen += 1
        if seen == target:
            os._exit(77)
""", str(stop_at))
                self.assertEqual(result.returncode, 77, result.stderr)
                a.write_text(json.dumps({**json.loads(a.read_text()), "program": 2}))
                self.apply(second)
                self.assertEqual(json.loads(a.read_text()), {"k": "v2", "program": 2})
                self.assertEqual(json.loads(b.read_text(encoding="utf-8")), {"k": "v2"})
                self.assertEqual(list(self.state.parent.iterdir()), [self.state.with_name("settings")])
                self.apply(self.empty)
                self.assertEqual(json.loads(a.read_text()), {"k": "personal", "program": 2})
                self.assertFalse(b.exists())

    def test_h7_broken_new_vs_existing(self):
        broken_new = self.home / ".config/broken-new.json"
        broken_new.parent.mkdir(parents=True)
        broken_new.write_text("{broken", encoding="utf-8")
        err = self.apply(self.merge_system({".config/broken-new.json": '{"a":1}'}), "check", False)
        self.assertIn("broken-new.json", err)
        self.assertIn("comments and trailing commas", err)

        pre = self.home / ".config/pre.json"
        pre.write_text('{"k":1}\n', encoding="utf-8")
        pre_sys = self.merge_system({".config/pre.json": '{"ours":1}'})
        self.apply(pre_sys)
        pre.write_text("{broken", encoding="utf-8")
        self.assertIn("pre.json", self.apply(pre_sys, "check"))
        err = self.apply(pre_sys, "link", True)
        self.assertIn("pre.json", err)
        self.assertEqual(pre.read_text(encoding="utf-8"), "{broken")
        # The preflight has already reported this. Any more output would leave the switch unfinished.
        result = subprocess.run([*command, "link", pre_sys], env=dict(os.environ, HOME=str(self.home), AGOS_REPAIR_HOME="1"),
                                text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        self.assertEqual(pre.read_text(encoding="utf-8"), "{broken")
        removed = self.apply(self.empty, "check")
        self.assertIn(".local/state/agos/settings", removed)
        self.assertIn("old values", removed)

    def test_h7_a_blocked_existing_file_does_not_stop_the_others(self):
        target = self.home / "dir/prefs"
        profile = self.merge_system({"dir/prefs": '{"k":1}'})
        self.apply(profile)
        for i, mode in enumerate(("read-only", "unreadable", "folder", "temporary")):
            with self.subTest(mode=mode):
                target.write_text('{"k":2}')
                tmp = target.with_name("prefs.agos-new")
                if mode == "temporary":
                    tmp.write_text("mine")
                elif mode == "folder":
                    target.parent.chmod(0o500)
                else:
                    target.chmod(0o400 if mode == "read-only" else 0)
                try:
                    updated = self.merge_system({"dir/prefs": '{"k":1}', "other": '{"n":%d}' % i})
                    self.assertIn("dir/prefs", self.apply(updated, "check"))
                    self.assertIn("dir/prefs", self.apply(updated))
                    self.assertEqual((self.home / "other").read_text(), '{"n":%d}' % i)
                finally:
                    target.parent.chmod(0o700)
                    target.chmod(0o600)
                self.assertEqual(target.read_text(), '{"k":2}')
                if mode == "temporary":
                    self.assertEqual(tmp.read_text(), "mine")
                    tmp.unlink()

    def test_h7_a_save_after_a_cut_keeps_the_original_value_for_undo(self):
        import json
        target = self.home / "prefs"
        first = self.merge_system({"prefs": '{"theme":"light"}'})
        for later in (self.empty, self.merge_system({"prefs": '{"theme":"blue"}'})):
            with self.subTest(later=later):
                target.write_text('{"theme":"dark","n":1}')
                self.apply(first)
                # Kill the linker after the list is durable, before the new file has a name.
                result = self.link_with_hook(later, """
def intervene(op, args):
    if op == "os.link" and args[1] == "prefs.agos-new":
        os._exit(77)
""")
                self.assertEqual(result.returncode, 77, result.stderr)
                self.assertEqual(json.loads(target.read_text()), {"theme": "light", "n": 1})
                target.write_text('{"theme":"light","n":2}')
                self.apply(later, "check")
                self.apply(later)
                self.apply(self.empty)
                self.assertEqual(json.loads(target.read_text()), {"theme": "dark", "n": 2})

    def test_h7_switch_from_our_link_to_a_writable_file(self):
        for link, path in (("prefs", "prefs"), ("tool", "tool/prefs"), ("old/link", "old")):
            with self.subTest(link=link, path=path):
                original = self.system(link)
                self.apply(original)
                target = self.home / path
                profile = self.merge_system({path: '{"theme":1}'})
                self.apply(profile, "check")
                self.assertTrue((self.home / link).is_symlink())
                self.apply(profile)
                self.assertFalse(target.is_symlink())
                self.assertEqual(target.read_text(), '{"theme":1}')
                self.apply(self.empty)
                self.assertFalse(target.exists())
                self.apply(original, "check")
                self.apply(original)
                self.assertTrue((self.home / link).is_symlink())
                self.apply(self.empty)

    def test_h7_undo_restores_a_folder_link_after_a_cut(self):
        original = self.system("tool")
        profile = self.merge_system({"tool/sub/prefs": '{"theme":1}'})
        self.apply(original)
        self.apply(profile)
        # Cut the undo after the setting is gone, before forgetting its old values.
        result = self.link_with_hook(original, """
def intervene(op, args):
    if op == "os.remove" and args[0] == ".local/state/agos/settings":
        os._exit(77)
""")
        self.assertEqual(result.returncode, 77, result.stderr)
        self.assertFalse((self.home / "tool/sub/prefs").exists())
        self.assertEqual(self.apply(original), "")
        self.assertTrue((self.home / "tool").is_symlink())
        self.assertEqual(self.apply(original, "check"), "")

    def test_h7_only_empty_folders_created_for_settings_go_away(self):
        personal = self.home / "personal"
        personal.mkdir()
        profile = self.merge_system({"personal/sub/prefs": '{"a":1}', "tool/prefs": '{"b":2}'})
        self.apply(profile)
        other = self.merge_system({"tool/prefs": '{"b":3}'})
        personal.chmod(0)
        try:
            for change in (profile, other):
                self.assertIn("personal/sub/prefs", self.apply(change, "check"))
                self.assertIn("personal/sub/prefs", self.apply(change))
            self.assertEqual((self.home / "tool/prefs").read_text(), '{"b":3}')
        finally:
            personal.chmod(0o700)
        note = self.home / "tool/note"
        note.write_text("mine")
        self.apply(self.empty)
        self.assertEqual(list(personal.iterdir()), [])
        self.assertEqual(note.read_text(), "mine")
        self.assertIn("tool", self.apply(self.system("tool"), "check", False))

    def test_h7_switch_to_a_link_explains_how_to_keep_personal_settings(self):
        for path, link in (("prefs", "prefs"), ("tool/prefs", "tool"), ("file", "file/inside")):
            with self.subTest(path=path, link=link):
                self.apply(self.merge_system({path: '{"theme":1}'}))
                message = self.apply(self.system(link), "check", False)
                self.assertIn("first apply", message.lower())
                self.assertIn("without ~/" + path.split("/")[0], message)
                self.assertEqual((self.home / path).read_text(), '{"theme":1}')
                self.apply(self.empty)

    def test_h7_only_our_link_can_give_way(self):
        self.apply(self.system("tool"))
        (self.home / "tool").unlink()
        personal = self.root / "personal"
        personal.mkdir()
        (self.home / "tool").symlink_to(personal)
        profile = self.merge_system({"tool/prefs": '{"theme":1}'})
        self.assertIn("tool", self.apply(profile, "check", False))
        self.apply(profile, success=None)
        self.assertTrue((self.home / "tool").is_symlink())
        self.assertEqual(list(personal.iterdir()), [])

    def test_h7_check_finds_unwritable_folders_before_switch(self):
        profile = self.merge_system({"dir/file": '{"theme":"new"}'})
        folder = self.home / "dir"
        folder.mkdir()
        self.state.parent.mkdir(parents=True)
        for blocked in (folder, self.state.parent):
            blocked.chmod(0o500)
            try:
                proc = self.start(profile, "check")
                _, error = proc.communicate(timeout=10)
                self.assertEqual(proc.returncode, 3, error)
                self.assertIn(blocked.name, error)
                self.assertFalse((folder / "file").exists())
                self.assertFalse((self.state.parent / "settings").exists())
            finally:
                blocked.chmod(0o700)

        self.apply(profile)
        self.state.parent.chmod(0o500)
        try:
            self.assertIn("agos", self.apply(self.empty, "check", False))
            self.assertTrue((folder / "file").is_file())
        finally:
            self.state.parent.chmod(0o700)

    def test_h7_foreign_temporary_files_and_settings_list_stay(self):
        profile = self.merge_system({"file": '{"theme":1}'})
        self.state.parent.mkdir(parents=True)
        for conflict in (self.home / "file.agos-new", self.state.parent / "settings"):
            with self.subTest(conflict=conflict):
                conflict.write_text("mine")
                self.assertIn(conflict.name, self.apply(profile, "check", False))
                self.assertEqual(conflict.read_text(), "mine")
                self.assertFalse((self.home / "file").exists())
                conflict.unlink()

    def test_h7_an_empty_private_file_is_not_a_settings_list(self):
        tmp = self.state.parent / "settings.new"
        tmp.parent.mkdir(parents=True)
        tmp.touch(mode=0o600)
        info = tmp.stat()
        tmp = tmp.rename(tmp.with_name(f"settings.new-{info.st_ino}-{info.st_size}-{info.st_mtime_ns}"))
        profile = self.merge_system({"file": '{"theme":1}'})
        self.apply(profile, "check")
        self.apply(profile)
        self.assertEqual(tmp.read_bytes(), b"")
        self.assertEqual((self.home / "file").read_text(), '{"theme":1}')

    def test_h7_a_file_at_the_temporary_name_stops_publication(self):
        profile = self.merge_system({"file": '{"theme":1}'})
        result = self.link_with_hook(profile, """
def intervene(op, args):
    if op == "os.link" and args[1].startswith("settings.new-"):
        with open(".local/state/agos/" + args[1], "x") as f:
            f.write("mine")
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("settings.new-", result.stderr)
        tmp, = self.state.parent.iterdir()
        self.assertEqual(tmp.read_text(), "mine")
        self.assertFalse((self.home / "file").exists())
        self.apply(profile)
        self.assertEqual(tmp.read_text(), "mine")

    def test_h7_a_temporary_file_that_wins_the_race_survives_recovery(self):
        profile = self.merge_system({"file": '{"theme":1}'})
        result = self.link_with_hook(profile, """
def intervene(op, args):
    if op == "os.rename" and args[1] == ".local/state/agos/settings":
        with open("file.agos-new", "x") as f:
            f.write("mine")
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("file.agos-new", result.stderr)
        self.assertFalse((self.home / "file").exists())
        self.apply(profile, success=None)
        self.assertEqual((self.home / "file.agos-new").read_text(), "mine")
        self.assertFalse((self.home / "file").exists())

    def cut_before_file(self, profile):
        result = self.link_with_hook(profile, """
def intervene(op, args):
    if op == "os.rename" and args[1] == "dir/file":
        os._exit(77)
""")
        self.assertEqual(result.returncode, 77, result.stderr)
        tmp = self.home / "dir/file.agos-new"
        self.assertTrue(tmp.exists())
        return tmp

    def test_h7_a_personal_edit_to_the_temporary_file_survives_a_cut(self):
        profile = self.merge_system({"dir/file": '{"n":1}'})
        tmp = self.cut_before_file(profile)
        tmp.write_text("mine")
        self.assertIn("dir/file.agos-new", self.apply(profile, success=None))
        self.assertEqual(tmp.read_text(), "mine")
        self.assertFalse((self.home / "dir/file").exists())

    def test_h7_a_blocked_folder_after_a_cut_does_not_stop_the_other_files(self):
        profile = self.merge_system({"dir/file": '{"n":1}'})
        self.apply(profile)
        updated = self.merge_system({"dir/file": '{"n":2}', "other": '{"n":3}'})
        tmp = self.cut_before_file(updated)
        folder = self.home / "dir"
        folder.chmod(0)
        try:
            self.assertIn("dir/file", self.apply(updated, "check"))
            self.assertIn("dir/file", self.apply(updated))
            self.assertEqual((self.home / "other").read_text(), '{"n":3}')
        finally:
            folder.chmod(0o700)
        self.apply(updated)
        self.assertFalse(tmp.exists())
        self.assertEqual((folder / "file").read_text(), '{"n":2}')

    def test_h7_a_private_copy_of_the_list_is_not_ours_to_remove(self):
        backup = self.state.with_name("settings.new")
        backup.parent.mkdir(parents=True)
        backup.touch(mode=0o600)
        text = '{"agos-settings": {}, "writing": {}}'
        backup.write_text(text)
        profile = self.merge_system({"file": '{"theme":1}'})
        for mode in ("check", "link"):
            with self.subTest(mode=mode):
                self.apply(profile, mode)
                self.assertEqual(backup.read_text(), text)
                self.assertEqual((self.home / "file").exists(), mode == "link")
        backup.write_text("personal")
        self.apply(self.empty, "check")
        self.apply(self.empty)
        self.assertEqual(backup.read_text(), "personal")

    def test_h7_undo_restores_values_and_removes_only_our_files(self):
        import json
        (self.home / "old").write_text('{"k":"mine","other":null}')
        (self.home / "pre").write_text('{}')
        for v in ("a", "b"):
            profile = self.merge_system({p: json.dumps({"k": v}) for p in ("old", "pre", "new", "edit")})
            self.apply(profile)
        (self.home / "edit").write_text('{"k":"mine"}')
        self.assertEqual((self.state.parent / "settings").stat().st_mode & 0o777, 0o600)
        self.apply(self.empty)
        self.assertEqual(json.loads((self.home / "old").read_text()), {"k": "mine", "other": None})
        self.assertEqual(json.loads((self.home / "pre").read_text()), {})
        self.assertFalse((self.home / "new").exists())
        self.assertEqual(json.loads((self.home / "edit").read_text()), {"k": "mine"})

    def test_h7_check_rejects_links_and_non_files(self):
        plain = self.home / "keep"
        plain.write_text("{}")
        (self.home / "sym").symlink_to(plain)
        (self.home / "folder").mkdir()
        os.mkfifo(self.home / "pipe")
        paths = ("sym", "folder", "pipe")
        error = self.apply(self.merge_system({path: '{"k":1}' for path in paths}), "check", False)
        for path in paths:
            self.assertIn(path, error)
        self.assertEqual(plain.read_text(), "{}")

    def test_h7_undo_after_a_program_removes_its_folder(self):
        profile = self.merge_system({"gone/file": '{"key":1}'})
        self.apply(profile)
        (self.home / "gone/file").unlink()
        (self.home / "gone").rmdir()
        self.apply(self.empty, "check")
        self.apply(self.empty)
        self.assertFalse((self.home / "gone").exists())

    def test_h7_a_save_during_merge_reuses_the_same_compose(self):
        import json
        files = {f"file{i}": '{"key":0}' for i in range(100)}
        profile = self.merge_system({**files, "one": '{"key":1}', "two": '{"key":2}'})
        (self.home / "one").write_text('{"other":0}')
        result = self.link_with_hook(profile, """
import resource
resource.setrlimit(resource.RLIMIT_NOFILE, (96, 96))
changed = False
def intervene(op, args):
    global changed
    if op == "subprocess.Popen":
        print("started")
    if not changed and op == "os.rename" and args[1] == ".local/state/agos/settings":
        changed = True
        with open("edit", "w") as f:
            f.write('{"other":3}')
        os.replace("edit", "one")
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), ["started"])
        self.assertTrue(all((self.home / p).read_text() == text for p, text in files.items()))
        self.assertEqual(json.loads((self.home / "one").read_text()), {"key": 1, "other": 3})
        self.assertEqual(json.loads((self.home / "two").read_text()), {"key": 2})
        self.apply(self.empty)
        self.assertEqual(json.loads((self.home / "one").read_text()), {"other": 3})

    def test_h7_new_parent_of_the_list_is_synced_before_publication(self):
        profile = self.merge_system({".local/prefs": '{"key":1}'})
        result = self.link_with_hook(profile, """
fsync = os.fsync
def sync(fd):
    fsync(fd)
    if os.path.samefile(fd, "."):
        print("home")
os.fsync = sync
def intervene(op, args):
    if op == "os.rename" and args[1] == ".local/prefs":
        print("publish")
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        steps = result.stdout.splitlines()
        self.assertIn("home", steps[:steps.index("publish")])


measure = sys.argv[1:2] == ["--time"]
command = sys.argv[2 if measure else 1:] or ["agos-home"]
unittest.main(argv=[sys.argv[0]], verbosity=2)
