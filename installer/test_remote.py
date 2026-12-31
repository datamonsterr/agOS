"""What an install over SSH decides: which files go where, when it refuses, and which config it takes.
No SSH and no disks. The VMs are in dev/tests/remote.py."""

import contextlib
import importlib.machinery
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE / "over_ssh"), str(HERE / "stick")]
import config  # noqa: E402
import files  # noqa: E402
import live  # noqa: E402
import plan  # noqa: E402
import probe  # noqa: E402

loader = importlib.machinery.SourceFileLoader("remote", str(HERE / "remote"))
remote = importlib.util.module_from_spec(importlib.util.spec_from_loader("remote", loader))
loader.exec_module(remote)
RULES = files.parse((HERE / "files.tsv").read_text())
# The words of grub-mkconfig in Debian 13 and Ubuntu 24.04.
RESET = """if [ "${next_entry}" ] ; then
   set default="${next_entry}"
   set next_entry=
   save_env next_entry
   set boot_once=true
"""


# Of nobody.
KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + "B" * 42 + "E"


def ready():
    return dict(
        user="user", name="studio", timezone="Etc/UTC", arch="x86_64", firmware="bios", system="Debian", model="Disk", home="/home/user", home_is_folder=True,
        root_fs="ext4", root_uuid="abcd-123", boot_type="part", boot_fs="ext4", boot_free=1024**3, root_free=9 * 1024**3, grub=True, resets=True, serial="test1",
        disk="/dev/disk/by-id/virtio-test1", size=40 * 1024**3, internal=True, arrays=[], root_disks=1, sector=512, unique=True, encrypted=False, secure_boot=False,
        nic="eth0", wifi=False, virtual=False, dhcp=True, mem=7600, filesystems=[], problems=[], others=[], also_agos=[], containers=[], host_key="ssh-ed25519 test", keys=[KEY],
        restricted_keys=0, tailscale=False, tailnet=False, goat2=False, files={a: [] for a in files.ACTIONS},
    )  # fmt: skip


class Plan(unittest.TestCase):
    def test_each_reason_to_refuse(self):
        self.assertEqual(plan.reasons(ready()), [])
        big = [["~/.goat2", 30 * 1000**3, 5]]
        for change, phrase in (
            (dict(arch="aarch64"), "64-bit"), (dict(mem=6092), "8 GB"), (dict(root_disks=2), "more than one disk"), (dict(root_disks=0), "no disk"),
            (dict(internal=False), "taken out"), (dict(arrays=["raid1"]), "raid1"), (dict(encrypted=True), "encrypted"), (dict(disk=""), "by-id"),
            (dict(serial=""), "serial"), (dict(serial="a b;c"), "serial"), (dict(unique=False), "serial"), (dict(size=10**9), "agOS needs"), (dict(sector=4096), "4096"),
            (dict(root_fs="btrfs"), "btrfs"), (dict(root_free=0), "/ has"), (dict(boot_free=0), "/boot has"), (dict(grub=False), "GRUB"),
            (dict(resets=False), "one-shot"), (dict(boot_type="lvm"), "one-shot"), (dict(secure_boot=True), "Secure Boot"), (dict(wifi=True), "Wi-Fi"),
            (dict(nic=""), "no network"), (dict(virtual=True), "network card"), (dict(dhcp=False), "DHCP"), (dict(host_key=""), "Ed25519"), (dict(keys=[]), "public key"),
            (dict(name="My_PC"), "My_PC"), (dict(name="vm"), "name vm"), (dict(also_agos=["/dev/sdb1"]), "/dev/sdb1"), (dict(timezone="../x"), "time zone"), (dict(home="/"), "folder of its own"), (dict(home_is_folder=False), "folder of its own"),
            (dict(problems=["something else"]), "something else"), (dict(files=dict(ready()["files"], first=big)), "~/.goat2 (30 GB)"),
        ):  # fmt: skip
            with self.subTest(change=change):
                found = plan.reasons(dict(ready(), **change))
                self.assertTrue(any(phrase in reason for reason in found), found)
        # A PC that was sold with 8 GB.
        self.assertEqual(plan.reasons(dict(ready(), mem=7500, root_fs="xfs")), [])
        self.assertTrue(plan.reasons(dict(ready(), files=dict(ready()["files"], kept=big)), room=10**9))

    def test_grub_forgets_the_entry_before_it_starts_it(self):
        self.assertTrue(probe.reset_once(RESET))
        self.assertFalse(probe.reset_once(RESET.replace("save_env next_entry", "")))
        self.assertFalse(probe.reset_once(RESET.replace("set next_entry=\n", "")))

    def test_address_is_data(self):
        self.assertEqual(plan.target("user@studio"), ("user", "studio"))
        for bad in ("", "user", "user@", "-F@studio", "user@-oPort=1", "user@foo;echo", "user@here\n", "a@b@c", "a/../../b@c"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                plan.target(bad)

    def test_the_plan_names_every_kind_of_file(self):
        found = {action: [[f"/of-{action}", 5 * 1000**2, 1]] for action in files.ACTIONS}
        text = "\n".join(plan.describe(dict(ready(), files=found, tailscale=True, others=["/dev/sdb (Other, 500 GB)"])))
        for phrase in ("serial number test1", "studio", "/of-first", "/of-home", "/of-again", "/of-kept", "/of-gone", "/dev/sdb", "Tailscale is not signed in"):
            self.assertIn(phrase, text)

    def test_containers_have_a_line_of_their_own(self):
        with TemporaryDirectory() as root:
            for path, text in (
                ("var/lib/docker/containers/0123456789abcdef/config.v2.json", '{"Name": "/db"}'), ("var/lib/docker/containers/fedcba9876543210/config.v2.json", "broken"),
                ("var/lib/containers/storage/overlay-containers/containers.json", '[{"id": "11", "names": ["web"]}]'),
                ("run/containerd/io.containerd.runtime.v2.task/k8s.io/2222222222222222/x", ""), ("run/containerd/io.containerd.runtime.v2.task/moby/0123456789abcdef/x", ""),
            ):  # fmt: skip
                Path(root, path).parent.mkdir(parents=True)
                Path(root, path).write_text(text)
            found = probe.look_at_containers(root)
        self.assertEqual(found, ["db", "fedcba987654", "k8s.io/222222222222", "web"])
        self.assertRegex("\n".join(plan.describe(dict(ready(), containers=found))), r"LOST +what 4 containers wrote .*: db, ")
        self.assertNotIn("LOST", "\n".join(plan.describe(ready())))

    def test_programs_and_old_home(self):
        selected = plan.answers(ready(), config.catalogue())
        self.assertIn("codex", selected["bundle"])
        self.assertFalse({"tailscale", "goat2"} & set(selected["bundle"]))
        selected = plan.answers(dict(ready(), goat2=True, tailscale=True, tailnet=True), config.catalogue())
        self.assertLessEqual({"tailscale", "goat2"}, set(selected["bundle"]))
        self.assertIn("L /home/user - - - - /home/agent", config.machine(selected, "bios"))
        self.assertNotIn("/home/agent -", config.machine(dict(selected, old_user="agent"), "bios"))
        with self.assertRaises(ValueError):
            config.machine(dict(selected, old_user="../../bad"), "uefi")

    def test_own_config_must_still_let_us_in(self):
        facts = ready()
        link = dict(path="/etc/tmpfiles.d/agos-old-home.conf", text="L /home/user - - - - /home/agent\n")
        machine = dict(name="studio", ssh=True, ssh_keys=[KEY + " me@pc"], boot={"Bios": {"disk": facts["disk"]}}, files=[link], services=[])
        self.assertEqual(plan.wrong_config(facts, [machine]), [])
        self.assertTrue(plan.wrong_config(facts, [machine, machine]))
        for change in (dict(ssh=False), dict(ssh_keys=[]), dict(name="wrong"), dict(boot="Uefi"), dict(files=[])):
            with self.subTest(change=change):
                self.assertEqual(len(plan.wrong_config(facts, [dict(machine, **change)])), 1)
        for change in (dict(goat2=True), dict(tailnet=True)):
            with self.subTest(change=change):
                self.assertEqual(len(plan.wrong_config(dict(facts, **change), [machine])), 1)


def answer(code=0, out=b"", err=b""):
    return subprocess.CompletedProcess([], code, out, err)


class Fake(remote.Machine):
    """A machine that answers `what` to the users in `whos`, and has `state` in its memory."""

    def __init__(self, folder, record, what=None, whos=(), state=None):
        super().__init__("user", "studio", Path(folder))
        self.record, self.what, self.whos, self.state = record, what, whos, state

    def look(self, whos):
        who = next((w for w in whos if w in self.whos), None)
        return (self.what, who) if who else (None, "no answer")

    def run(self, who, remote, data=None, seconds=120):
        return answer(out=remote_state(self.state))


def remote_state(state):
    return remote.json.dumps(state).encode()


class Steps(unittest.TestCase):
    """What the command does with the answers of the machine."""

    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        for patch in (mock.patch.object(remote.time, "sleep"), contextlib.redirect_stdout(io.StringIO())):
            patch.__enter__()
            self.addCleanup(patch.__exit__, None, None, None)

    def in_memory(self, before, after, code):
        """The state before the erase begins, the one after it, and how the connection ends that begins it."""
        machine = Fake(self.folder, dict(id="1", facts=dict(ready(), next_address="")), "memory", ["root"], after)
        watch = mock.Mock(now=dict(before, id="1"))
        watch.state.side_effect = lambda *_: watch.now
        watch.silent.side_effect = [0, 0, 99]
        codes = iter([code, 0, 0, 0])

        def live(machine, command, *_, **__):
            if command.startswith("install") and code == 0:
                watch.now = dict(after, id="1")
            return answer(next(codes))

        with mock.patch.object(remote, "Watch", return_value=watch), mock.patch.object(remote, "live", side_effect=live), \
                mock.patch.object(remote, "prepare"), mock.patch.object(remote, "back_to_linux", side_effect=remote.Stop("back to the old Linux")):  # fmt: skip
            remote.in_memory(machine, "test1")
        return machine

    def test_a_lost_connection_is_not_a_refusal(self):
        ready_now, erasing = dict(phase="ready", step="", error=""), dict(phase="erasing", step="base", error="")
        self.in_memory(ready_now, erasing, 255)
        self.assertTrue(self.in_memory(ready_now, erasing, 0).record["erased"])

    def test_an_old_failure_does_not_end_a_new_try(self):
        # What `watch` has said last can be from before.
        machine = Fake(self.folder, dict(id="1", facts=ready()), "memory", ["root"], dict(phase="failed", step="", error=""))
        watch = mock.Mock(now=dict(id="1", phase="failed", step="", error="of the first try"))
        watch.state.side_effect = lambda *_: watch.now
        watch.silent.side_effect = [0, 99]
        with mock.patch.object(remote, "Watch", return_value=watch), mock.patch.object(remote, "live", return_value=answer()), mock.patch.object(remote, "prepare"):
            remote.in_memory(machine, "test1")

    def test_only_the_machine_knows_that_it_is_erased(self):
        machine = Fake(self.folder, dict(id="1", facts=ready()))
        before, after = dict(phase="ready", step="", error=""), dict(phase="ready", step="", error="the config is wrong")
        with self.assertRaisesRegex(remote.Stop, "back to the old Linux"):
            self.in_memory(before, after, 0)
        machine = remote.Machine("user", "studio", self.folder)
        self.assertNotIn("erased", machine.record)
        # And the next run finds the old Linux, whatever the last one thought.
        for record in (machine.record, dict(machine.record, erased=1), dict(machine.record, asked=1)):
            machine = Fake(self.folder, record, "linux", ["user"])
            with mock.patch.object(remote, "make_plan", return_value=ready()) as looked:
                remote.work(machine, mock.Mock(erase=None))
            self.assertTrue(looked.called)
            self.assertNotIn("erased", machine.record)

    def test_the_only_copy_stays(self):
        for record, stays in ((dict(finished=1, erased=1), True), (dict(erased=1), True), (dict(asked=1), True), (dict(), False)):
            with self.subTest(record=record):
                copy, older = self.folder / "files-1", self.folder / "files-0"
                for folder in (copy, older):
                    folder.mkdir(exist_ok=True)
                    (folder / "home.tar.zst").write_text("x")
                machine = Fake(self.folder, dict(record, id="1", facts=ready()), "linux", ["user"])
                with mock.patch.multiple(remote, make_plan=mock.Mock(return_value=ready()), get_system=mock.Mock(return_value=(None, None)), pin=mock.DEFAULT,
                                         start_installer=mock.DEFAULT, in_memory=mock.DEFAULT, wait_for_agos=mock.DEFAULT, on_agos=mock.DEFAULT):  # fmt: skip
                    # Also after a run that only looks at the plan.
                    remote.work(machine, mock.Mock(erase=None))
                    remote.work(machine, mock.Mock(erase="test1"))
                self.assertEqual(copy.exists(), stays)
                self.assertTrue(older.exists())

    def test_another_linux_after_the_erase(self):
        for record, says in ((dict(asked=1), "its disk was not erased"), (dict(erased=1), "files-1. Nothing here deletes them")):
            with self.subTest(record=record):
                machine = Fake(self.folder, dict(record, id="1", facts=ready(), files=str(self.folder / "files-1")), "linux", ["user"])
                with self.assertRaises(remote.Stop) as stop:
                    remote.wait_for_agos(machine)
                self.assertIn(says, str(stop.exception))
                self.assertEqual("not erased" in str(stop.exception), "asked" in record)
                self.assertNotIn("erased", machine.record)

    def test_another_host_key_deletes_no_copy(self):
        (self.folder / "files-1").mkdir()
        machine = remote.Machine("user", "studio", self.folder)
        with mock.patch.object(machine, "run", return_value=answer(255, err=b"@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @")):
            with self.assertRaises(remote.Stop) as stop:
                machine.look(["user"])
        self.assertIn("files-1", str(stop.exception))
        self.assertIn("move", str(stop.exception))
        self.assertNotIn("right, delete", str(stop.exception))


class Return(unittest.TestCase):
    """return.sh and live.py, with files in a folder of their own."""

    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name

    def path(self, name):
        return Path(self.folder, name)

    def start(self, uptime, **files_there):
        self.path("uptime").write_text(f"{uptime}.12 400.00\n")
        for name, text in files_there.items():
            self.path(name).write_text(text)
        script = (HERE / "over_ssh/return.sh").read_text()
        for old, new in (("/.agos-remote", self.folder), ("/proc/uptime", f"{self.folder}/uptime"), ("/proc/sysrq-trigger", f"{self.folder}/restarted"),
                         ("/dev/kmsg", "/dev/null"), ("sleep 2", "sleep 0.02")):  # fmt: skip
            script = script.replace(old, new)
        self.path("bin").mkdir(exist_ok=True)
        # The clock of this machine is wrong by 7 hours, as with a clock in local time.
        self.path("bin/date").write_text("#!/bin/sh\necho $(($(/usr/bin/env -i PATH=$REAL date +%s) + 25200))\n")
        self.path("bin/date").chmod(0o755)
        process = subprocess.Popen(["sh", "-e", "-c", script], env=dict(os.environ, REAL=os.environ["PATH"], PATH=f"{self.folder}/bin:{os.environ['PATH']}"))
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process

    def restarts(self, seconds=3):
        end = time.monotonic() + seconds
        while time.monotonic() < end and not self.path("restarted").exists():
            time.sleep(0.01)
        return self.path("restarted").exists()

    def test_the_clock_does_not_matter(self):
        self.start(1000, alive="900")
        self.assertFalse(self.restarts(0.3))
        self.path("uptime").write_text("1049.99 1.0\n")
        self.assertFalse(self.restarts(0.3))
        self.path("uptime").write_text("1050.00 1.0\n")
        self.assertTrue(self.restarts())

    def test_it_restarts_or_erases_and_never_both(self):
        with mock.patch.object(live, "WORK", self.folder):
            for _ in range(40):
                for name in ("decided", "restarted"):
                    with contextlib.suppress(FileNotFoundError):
                        self.path(name).unlink()
                process = self.start(1000, alive="1000")
                time.sleep(0.03)
                self.path("uptime").write_text("1150.00 1.0\n")
                time.sleep(0.02 * (_ % 8) / 8)
                erases = live.claim("erase")
                self.assertNotEqual(erases, self.restarts(0.1 if erases else 3))
                process.kill()
            # Who asks for the way back after that gets an answer.
            self.path("decided").unlink()
            self.assertTrue(live.claim("erase"))
            self.assertTrue(live.claim("erase"))
            with self.assertRaises(live.Failed):
                live.leave()


class Files(unittest.TestCase):
    def test_each_rule_has_an_action_and_a_reason(self):
        self.assertTrue(RULES)
        for action, path, reason in RULES:
            with self.subTest(path=path):
                self.assertIn(action, files.ACTIONS)
                self.assertTrue(path and reason.strip())
                # Only what is outside the home folder can be in no copy.
                self.assertEqual(action in ("gone", "kept"), path.startswith("/"))

    def test_work_wins_even_inside_a_cache(self):
        expected = {
            ".goat2/threads.sqlite": "first", ".local/share/goat2-provider-tools/x/node_modules/y": "first", ".claude/plugins/x/node_modules/y": "first", ".local/share/goat2-host/state": "first",
            ".local/share/goat2-host/versions/1/bin": "again", ".ssh/private": "first", ".config/gh/hosts.yml": "first", ".codex/auth.json": "first",
            ".claude.json": "first", ".local/bin/claude": "again", ".local/bin/mine": "home", ".config/systemd/user/goat2-host.service": "again",
            ".config/systemd/user/default.target.wants/goat2-host.service": "again", ".config/systemd/user/my.service": "first",
            ".cache/junk": "again", ".npm/_cacache/index": "again", "web/node_modules/pkg": "again", "tagged/entry": "again", "invalid/entry": "home",
            ".cache/proj/.git/HEAD": "home", ".cache/proj/file": "home", ".cache/proj/.env": "home", "tagged/.env.local": "home", ".cache/worktree/.git": "home",
            ".cache/worktree/ignored": "home", "web/node_modules/edit/.git/index": "home", "web/node_modules/edit/src": "home", "repo/.git/HEAD": "home",
            "bare/HEAD": "home", "bare/objects/x": "home", "bare/refs/x": "home", "bare/node_modules/x": "home", "plain/with\nnewline": "home", "outside": "home",
            "/usr/bin/ls": "gone", "/usr/local/bin/mine": "kept", "/usr/src/fix/.git/HEAD": "kept", "/usr/src/fix/file": "kept", "/etc/fstab": "kept",
            "/var/lib/docker/overlay2/x": "gone", "/var/lib/docker/volumes/db/_data": "kept", "/home/you/node_modules/x": "kept", "/srv/app/.env": "kept",
        }  # fmt: skip
        with TemporaryDirectory() as root:
            home = Path(root, "home/user")
            for path in expected:
                file = Path(root + path) if path.startswith("/") else home / path
                file.parent.mkdir(parents=True, exist_ok=True)
                if path == "outside":
                    file.symlink_to("/etc")
                else:
                    file.write_text("x")
            (home / "tagged/CACHEDIR.TAG").write_bytes(files.SIGNATURE)
            (home / "invalid/CACHEDIR.TAG").write_text("wrong")
            (home / "cycle").symlink_to(home)
            Path(root, ".agos-remote").mkdir()
            rules = files.Rules(RULES, "/home/user")
            found = {path: action for action, path, _ in files.walk(root, rules)}
            for path, action in expected.items():
                with self.subTest(path=path):
                    self.assertEqual(found[path if path.startswith("/") else f"/home/user/{path}"], action)
            self.assertFalse([p for p in found if p.startswith(("/home/user/cycle/", "/home/user/outside/", "/.agos-remote"))])
            # The probe looks at the real root, and calls it "".
            self.assertTrue(next(files.walk("", rules)))
            # Each file is in the plan, once.
            sums = files.summarize(root, rules)
            self.assertEqual(sum(n for groups in sums.values() for _, n in groups.values()), sum(not Path(root + p).is_dir() or Path(root + p).is_symlink() for p in found))

    def test_what_git_does_not_have_is_made_again(self):
        """Also in a checkout, and in what travels in memory: the worktrees of agents have a lot of it."""
        def git(folder, *words):
            subprocess.run(["git", "-C", folder, "-c", "user.name=Test", "-c", "user.email=test@example.org", *words],
                           check=True, capture_output=True, env=dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1"))  # fmt: skip

        def put(path, content="x"):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content) if isinstance(content, bytes) else path.write_text(content)

        for version in ("2", "4"):
            with self.subTest(index=version), TemporaryDirectory() as root:
                home = Path(root, "home/user")
                app, task = home / "code/app", home / ".goat2/worktrees/task"
                app.mkdir(parents=True)
                git(app, "init", "-q", "-b", "main")
                git(app, "config", "index.version", version)
                for path in ("a", "file", "vendor/node_modules/patched/index.js", "vendor/node_modules-notes", "tracked/file", "zz"):
                    put(app / path)
                put(app / "tracked/CACHEDIR.TAG", files.SIGNATURE)
                git(app, "add", "--all")
                git(app, "commit", "-qm", "one")
                git(app, "worktree", "add", "-q", task, "-b", "task")
                # On its own disk, this machine calls it /home/user.
                (task / ".git").write_text((task / ".git").read_text().replace(root, ""))
                for top in (app, task):
                    put(top / "node_modules/pkg/index.js")
                    put(top / "node_modules/pkg/.env")
                    put(top / "node_modules/fork/.git/HEAD")
                    put(top / "node_modules/fork/src")
                    put(top / "target/CACHEDIR.TAG", files.SIGNATURE)
                    put(top / "target/debug/app")
                    put(top / "draft")
                put(home / ".cache/clone/.git/index", b"DIRC not an index")
                put(home / ".cache/clone/node_modules/x")
                put(home / ".codex/tmp/CACHEDIR.TAG", files.SIGNATURE)
                put(home / ".codex/tmp/x")
                put(Path(root, "var/cache/build/.git/HEAD"))
                put(Path(root, "var/cache/build/node_modules/x"))
                found = {path: action for action, path, _ in files.walk(root, files.Rules(RULES, "/home/user"))}
                for top, stays in (("code/app", "home"), (".goat2/worktrees/task", "first")):
                    for path, action in {
                        "node_modules/pkg/index.js": "again", "target/debug/app": "again", "draft": stays, "file": stays, "node_modules/pkg/.env": stays,
                        # A checkout in it stays whole.
                        "node_modules/fork/src": stays, "node_modules/fork/.git/HEAD": stays,
                        # Git has these.
                        "vendor/node_modules/patched/index.js": stays, "tracked/file": stays,
                    }.items():  # fmt: skip
                        with self.subTest(path=f"{top}/{path}"):
                            self.assertEqual(found[f"/home/user/{top}/{path}"], action)
                # In doubt, it is work.
                self.assertEqual(found["/home/user/.cache/clone/node_modules/x"], "home")
                self.assertEqual(found["/home/user/.codex/tmp/x"], "again")
                self.assertEqual(found["/var/cache/build/node_modules/x"], "kept")


if __name__ == "__main__":
    unittest.main()
