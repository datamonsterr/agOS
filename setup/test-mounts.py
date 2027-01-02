"""Exercise the real activation steps with private files and no host systemd or disk operations."""
import importlib.util
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch


class LiveTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        source = Path(__file__).resolve().parents[1] / "nix/agos/live.py"
        spec = importlib.util.spec_from_file_location("live", source)
        self.live = importlib.util.module_from_spec(spec)
        with patch.object(sys, "argv", [str(source), "apply", "", str(self.root)]), patch("sys.exit"):
            spec.loader.exec_module(self.live)
        self.live.new = self.root / "new"
        self.live.old = [self.root / "old"]
        for system in [self.live.new, *self.live.old]:
            (system / "agos").mkdir(parents=True)
            (system / "units").mkdir()


class MountSafety(LiveTest):
    def setUp(self):
        super().setUp()
        self.target = self.root / "target"
        self.target.mkdir()
        self.source = self.root / "source"
        self.source.mkdir()
        self.unit = "srv-data.mount"
        self.define(self.live.new)
        self.real_run = subprocess.run
        ok = subprocess.CompletedProcess([], 0, "", "")
        self.commands = self.enterContext(patch("subprocess.run", return_value=ok))

    def define(self, system, source=None, kind=""):
        opts = f"Type={kind}\nOptions=nofail" if kind else "Options=bind,nofail"
        (system / "agos/mounts").write_text(self.unit + "\n")
        (system / "units" / self.unit).write_text(
            f"[Mount]\nWhere={self.target}\nWhat={source or self.source}\n{opts}\n"
        )

    def mounted(self, entries):
        lines = self.live.lines

        def read(path):
            if str(path) != "/proc/self/mountinfo":
                return lines(path)
            return [f"49 5 8:1 /{root} {target} rw - {kind} {source} rw"
                    for target, root, kind, source in entries]

        self.enterContext(patch.object(self.live, "lines", side_effect=read))

    def test_new_target_must_be_free_even_for_the_requested_source(self):
        self.live.checking = True
        self.mounted([(self.target, "source", "ext4", "/dev/vdb")])
        with self.assertRaisesRegex(ValueError, str(self.target)):
            self.live.mounts()
        self.commands.assert_not_called()

    def test_never_stop_a_replacement_mount_even_on_undo(self):
        self.live.new, self.live.old = self.live.old[0], [self.live.new]
        self.mounted([(self.target, "foreign", "ext4", "/dev/vdb")])
        self.live.checking = True
        with self.subTest(stage="check"), self.assertRaisesRegex(ValueError, str(self.target)):
            self.live.mounts()
        self.live.checking = False
        for self.live.back in (False, True):
            with self.subTest(back=self.live.back), self.assertRaisesRegex(ValueError, str(self.target)):
                self.live.mounts_switch()
        self.commands.assert_not_called()

    def test_stacked_mounts_have_no_unambiguous_owner(self):
        self.define(self.live.old[0], "192.0.2.2:/", "nfs4")
        self.mounted([(self.target, "", "nfs4", server) for server in ("192.0.2.3:/", "192.0.2.2:/")])
        self.live.checking = True
        with self.assertRaisesRegex(ValueError, str(self.target)):
            self.live.mounts()

    def test_bind_source_is_relative_to_the_enclosing_mount_root(self):
        self.define(self.live.old[0])
        self.mounted([(self.root, "base", "ext4", "/dev/vdb"),
                      (self.target, "base/source", "ext4", "/dev/vdb")])
        self.live.checking = True
        self.live.mounts()
        self.define(self.live.old[0], self.root / "replacement")
        with self.assertRaisesRegex(ValueError, str(self.target)):
            self.live.mounts()

    def test_network_source_must_match_without_entering_the_share(self):
        self.define(self.live.old[0], "192.0.2.2:/", "nfs4")
        self.mounted([(self.target, "", "nfs4", "192.0.2.2:/")])
        self.live.checking = True
        with patch("os.scandir", wraps=os.scandir) as scan:
            self.live.mounts()
            self.assertNotIn(str(self.target), str(scan.call_args_list))
        self.define(self.live.old[0], "192.0.2.3:/", "nfs4")
        with self.assertRaisesRegex(ValueError, str(self.target)):
            self.live.mounts()

    def test_same_export_subtree_and_wrong_type_are_foreign(self):
        self.define(self.live.new, "192.0.2.2:/", "nfs4")
        self.live.new, self.live.old = self.live.old[0], [self.live.new]
        for root, kind in (("subtree", "nfs4"), ("", "cifs")):
            self.mounted([(self.target, root, kind, "192.0.2.2:/")])
            for self.live.back in (False, True):
                for action in (self.live.mounts, self.live.mounts_switch):
                    with self.subTest(root=root, kind=kind, undo=self.live.back, action=action.__name__), \
                         self.assertRaisesRegex(ValueError, str(self.target)):
                        action()
        self.commands.assert_not_called()

    def test_bind_source_cannot_have_a_symlink_component(self):
        alias = self.root / "alias"
        alias.symlink_to(self.source)
        (self.source / "sub").mkdir()
        for source in (alias, alias / "sub"):
            self.define(self.live.new, source)
            with self.subTest(source=source), self.assertRaisesRegex(ValueError, str(alias)):
                self.live.mounts()
        self.commands.assert_not_called()

    def test_bind_must_match_both_source_and_type(self):
        self.define(self.live.old[0])
        for kind, source in (("ext4", "/dev/vdc"), ("xfs", "/dev/vdb")):
            self.mounted([(self.root, "base", "ext4", "/dev/vdb"),
                          (self.target, "base/source", kind, source)])
            with self.subTest(kind=kind, source=source), self.assertRaisesRegex(ValueError, str(self.target)):
                self.live.mounts()

    def test_undo_to_an_older_unit_leaves_even_hidden_files_alone(self):
        sentinel = self.target / ".keep"
        sentinel.write_text("visible")
        self.live.back = True
        with patch.object(self.live, "say") as say:
            self.live.mounts_switch()
        self.assertIn(str(self.target), str(say.call_args_list))
        self.assertNotIn("start", str(self.commands.call_args_list))
        self.assertEqual(sentinel.read_text(), "visible")

    def test_virtual_mount_matches_its_own_source(self):
        self.define(self.live.old[0], "tmpfs", "tmpfs")
        self.define(self.live.new, "tmpfs", "tmpfs")
        self.mounted([(self.target, "", "tmpfs", "tmpfs")])
        self.live.checking = True
        self.live.mounts()
        self.mounted([(self.target, "", "ext4", "/dev/vdb")])
        with self.assertRaisesRegex(ValueError, str(self.target)):
            self.live.mounts()

    def test_raid_mount_matches_by_uuid_even_without_udev_symlink(self):
        first = "12345678:90abcdef:12345678:90abcdef"
        second = "12345678:90abcdef:12345678:90abcdee"
        (self.live.new / "agos/mounts").unlink()
        (self.live.new / "units" / self.unit).unlink()
        (self.live.old[0] / "agos/mounts").write_text(f"{self.unit}\nraid-data.service\n")
        (self.live.old[0] / "units" / self.unit).write_text(
            f"[Mount]\nWhere={self.target}\nWhat=/dev/md/data\nType=ext4\nOptions=nofail\n"
        )
        (self.live.old[0] / "units/raid-data.service").write_text(
            f"[Unit]\nX-Agos-Raid-UUID={first}\n[Service]\nExecStart=/bin/true\n"
        )
        blk = SimpleNamespace(st_mode=stat.S_IFBLK | 0o660, st_rdev=os.makedev(8, 1))
        real_stat = os.stat

        def fake_stat(p, *args, **kwargs):
            if str(p) == "/dev/md0":
                return blk
            if str(p) == "/dev/md/data":
                raise FileNotFoundError(p)
            return real_stat(p, *args, **kwargs)

        self.mounted([(self.target, "", "ext4", "/dev/md0")])
        self.live.checking = False
        with patch("os.stat", side_effect=fake_stat), \
             patch.object(self.live, "run", return_value=f"MD_UUID={second}\n"):
            with self.assertRaisesRegex(ValueError, str(self.target)):
                self.live.mounts_switch()
            self.commands.assert_not_called()
        with patch("os.stat", side_effect=fake_stat), \
             patch.object(self.live, "run", return_value=f"MD_UUID={first}\n"):
            self.live.mounts_switch()
            self.assertIn("stop", str(self.commands.call_args_list))

    def test_a_local_source_is_checked_even_when_replacing_an_active_mount(self):
        net = self.root / "net"
        self.define(self.live.old[0])
        self.mounted([(net, "", "nfs4", "host:/"),
                      (self.root, "", "ext4", "/dev/vdb"), (self.target, "source", "ext4", "/dev/vdb")])
        self.define(self.live.new, net / "share")
        with self.assertRaisesRegex(ValueError, "network mount"):
            self.live.mounts()
        self.commands.assert_not_called()

    def test_never_probes_below_a_network_mount_or_alias(self):
        net = self.root / "net"
        net.mkdir()
        alias = self.root / "alias"
        alias.symlink_to(net)
        net_bind = self.root / "net-bind"
        net_bind.mkdir()
        self.mounted([
            (net, "", "nfs4", "192.0.2.2:/"),
            (net_bind, "sub", "nfs4", "192.0.2.2:/"),
        ])

        def forbid(fn):
            def wrapped(path, *args, **kwargs):
                text = os.fspath(path)
                for blocked in (str(net), str(net_bind)):
                    if text == blocked or text.startswith(blocked + "/"):
                        raise AssertionError(f"probed silent network path {text}")
                return fn(path, *args, **kwargs)
            return wrapped

        with patch("os.path.lexists", side_effect=forbid(os.path.lexists)), \
             patch("os.scandir", side_effect=forbid(os.scandir)), \
             patch("os.stat", side_effect=forbid(os.stat)), \
             patch("os.lstat", side_effect=forbid(os.lstat)):
            for source in (net, net / "child", net_bind / "child", alias / "child"):
                self.define(self.live.new, source)
                with self.subTest(source=source), self.assertRaisesRegex(ValueError, "network mount|symlink"):
                    self.live.mounts()
            self.commands.assert_not_called()

            for child in (net / "child", alias / "child", net_bind / "child"):
                with self.subTest(child=child.name, parent=child.parent.name):
                    (self.live.old[0] / "agos/mounts").unlink(missing_ok=True)
                    (self.live.old[0] / "units" / self.unit).unlink(missing_ok=True)
                    (self.live.new / "agos/mounts").write_text(self.unit + "\n")
                    (self.live.new / "units" / self.unit).write_text(
                        f"[Mount]\nWhere={child}\nWhat=/dev/disk/by-uuid/1111-2222\nType=ext4\nOptions=nofail\n"
                    )
                    self.live.checking = True
                    self.live.back = False
                    with self.assertRaisesRegex(ValueError, "symlink" if child.parent == alias else "network mount"):
                        self.live.mounts()

                    # An already-configured child during a service-only apply or undo must not probe or fail.
                    (self.live.old[0] / "agos/mounts").write_text(self.unit + "\n")
                    (self.live.old[0] / "units" / self.unit).write_text(
                        f"[Mount]\nWhere={child}\nWhat=/dev/disk/by-uuid/1111-2222\nType=ext4\nOptions=nofail\n"
                    )
                    with patch.object(self.live, "say") as say:
                        self.live.mounts()
                        self.live.checking = False
                        self.live.back = True
                        self.live.mounts()
                    self.assertIn(str(child), str(say.call_args_list))

                    # Starting a child below a network mount must not probe or start it.
                    (self.live.old[0] / "units" / self.unit).unlink()
                    self.live.checking = False
                    self.live.back = True
                    self.live.mounts_busy = False
                    with patch.object(self.live, "say") as say:
                        self.live.mounts_switch()
                    self.assertTrue(self.live.mounts_busy)
                    self.assertNotIn("start", str(self.commands.call_args_list))

    def test_switch_mounts_treats_every_nonzero_exit_as_dirty(self):
        repo = Path(__file__).resolve().parents[1]
        for code, want_ok in ((0, True), (1, False), (2, False), (124, False)):
            stub = self.root / f"stub-{code}.py"
            stub.write_text(f"import sys; sys.exit({code})\n")
            res = self.real_run(
                ["bash", "-c",
                 f'. "{repo}/nix/agos/live.sh"; changes=([mounts]=1); LIVE_FILES="{stub}"; '
                 f'switch_mounts apply "{self.live.new}" "{self.live.old[0]}"'],
                capture_output=True, text=True,
            )
            with self.subTest(code=code):
                self.assertEqual(res.returncode == 0, want_ok)

    def test_rejected_start_reports_failure_marks_dirty_and_retries(self):
        self.mounted([(self.root, "", "ext4", "/dev/vdb")])
        self.commands.return_value = subprocess.CompletedProcess(
            [], 1, "Failed to start srv-data.mount: Unit is masked.\n", ""
        )
        self.live.checking = False
        self.live.back = False
        self.live.mounts_busy = False
        with patch.object(self.live, "say") as say:
            self.live.mounts_switch()
        self.assertTrue(self.live.mounts_busy)
        self.assertIn("srv-data.mount", str(say.call_args_list))
        self.assertIn("masked", str(say.call_args_list))

        # Dirty /run/agos-live keeps the previous generation alongside new so the next apply retries.
        self.live.old = [self.root / "old", self.live.new]
        self.live.mounts_busy = False
        self.commands.reset_mock()
        self.commands.return_value = subprocess.CompletedProcess([], 0, "", "")
        self.live.mounts_switch()
        self.assertFalse(self.live.mounts_busy)
        self.assertIn("start", str(self.commands.call_args_list))

    def test_helper_failure_before_stop_retries_on_next_apply(self):
        self.live.new, self.live.old = self.live.old[0], [self.live.new]
        self.live.checking = False
        self.live.back = False
        with patch.object(self.live, "mountinfo_targets", side_effect=ValueError("cannot read mountinfo")):
            with self.assertRaises(ValueError):
                self.live.mounts_switch()
        self.commands.assert_not_called()

        # Next apply still sees the previous generation in /run/agos-live and completes the stop.
        self.live.old = [*self.live.old, self.live.new]
        self.mounted([(self.target, "source", "ext4", "/dev/vdb")])
        self.commands.reset_mock()
        self.commands.return_value = subprocess.CompletedProcess([], 0, "", "")
        with patch.object(self.live, "mountinfo_targets", side_effect=[
            {str(self.target): [("8:1", "/source", "ext4", "/dev/vdb")],
             str(self.root): [("8:1", "/", "ext4", "/dev/vdb")]},
            {str(self.root): [("8:1", "/", "ext4", "/dev/vdb")]},
        ]):
            self.live.mounts_busy = False
            self.live.mounts_switch()
        self.assertFalse(self.live.mounts_busy)
        self.assertIn("stop", str(self.commands.call_args_list))
        self.assertIn("reset-failed", str(self.commands.call_args_list))

    def test_prefailed_external_mount_and_swap_stay_known_without_restart(self):
        repo = Path(__file__).resolve().parents[1]
        activate = (repo / "nix/agos/activate.sh").read_text()
        check = (repo / "nix/agos/check.sh").read_text()
        loop = re.search(r"known=''.*?^done < <\(systemctl [^\n]+\)", activate, re.M | re.S)
        no_failed = re.search(r"^no_failed_service\(\) \{.*?^\}", check, re.M | re.S)
        self.assertIsNotNone(loop)
        self.assertIsNotNone(no_failed)

        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        ctl = bin_dir / "systemctl"
        ctl.write_text(
            "#!/usr/bin/env bash\n"
            "if [[ $2 == --failed ]]; then\n"
            "  printf 'external.mount loaded failed failed External\\n'\n"
            "  printf 'external.swap loaded failed failed External swap\\n'\n"
            "else\n"
            "  printf 'external.mount loaded failed failed External\\n'\n"
            "  printf 'external.swap loaded failed failed External swap\\n'\n"
            "  printf 'srv-managed.mount loaded failed failed Managed\\n'\n"
            "fi\n"
        )
        ctl.chmod(0o755)
        no_storage = self.root / "plain"
        (no_storage / "units").mkdir(parents=True)
        (no_storage / "units/srv-managed.mount").write_text("[Mount]\nWhere=/srv/managed\n")
        script = (
            f'set -euo pipefail\n'
            f'PATH="{bin_dir}:$PATH"\n'
            f'declare -A changes=()\n'
            f'new="{no_storage}"\n'
            f'ran=("{no_storage}")\n'
            f'same_text() {{ [[ -f $1/$3 && -f $2/$3 && $(<"$1/$3") == "$(<"$2/$3")" ]]; }}\n'
            f'{loop[0]}\n'
            f'printf "STOPPED=%s\\n" "${{stopped[*]}}"\n'
            f'AGOS_KNOWN_FAILED=$known\n'
            f'{no_failed[0]}\n'
            f'no_failed_service\n'
        )
        res = self.real_run(["bash", "-c", script], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("STOPPED=\n", res.stdout)

    def test_mounts_switch_batches_queries_and_resets_under_one_deadline(self):
        (self.live.new / "agos/mounts").unlink()
        (self.live.new / "units" / self.unit).unlink()
        old = self.live.old[0]
        units = ["srv-a.mount", "srv-b.mount", "srv-c.mount", "raid-x.service", "dev-swap.swap"]
        (old / "agos/mounts").write_text("\n".join(units) + "\n")
        for idx, name in enumerate(("a", "b", "c")):
            d = self.root / f"m{idx}"
            d.mkdir()
            (old / "units" / f"srv-{name}.mount").write_text(
                f"[Mount]\nWhere={d}\nWhat={self.source}\nOptions=bind,nofail\n"
            )
        (old / "units/raid-x.service").write_text("[Unit]\nX-Agos-Raid-UUID=12345678:90abcdef:12345678:90abcdef\n")
        self.mounted([(self.root, "", "ext4", "/dev/vdb"),
                      (self.root / "m2", "source", "ext4", "/dev/vdb")])

        calls = []
        clock = [0.0]

        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            clock[0] += 0.4
            if "show" in cmd:
                return subprocess.CompletedProcess(cmd, 0, "Id=srv-a.mount\nActiveState=inactive\n\nId=srv-b.mount\nActiveState=inactive\n", "")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        self.live.checking = False
        self.live.back = False
        self.live.mounts_busy = False
        with patch("subprocess.run", side_effect=fake_run), \
             patch("time.monotonic", side_effect=lambda: clock[0]), \
             patch.object(self.live, "say"):
            self.live.mounts_switch()

        show_calls = [c for c in calls if "show" in c]
        reset_calls = [c for c in calls if "reset-failed" in c]
        self.assertEqual(len(show_calls), 1, f"expected 1 batched show call, got {show_calls}")
        self.assertIn("srv-a.mount", show_calls[0])
        self.assertIn("srv-b.mount", show_calls[0])
        self.assertEqual(len(reset_calls), 1, f"expected 1 batched reset-failed call, got {reset_calls}")
        for u in ("srv-a.mount", "srv-b.mount", "raid-x.service", "dev-swap.swap"):
            self.assertIn(u, reset_calls[0])
        self.assertTrue(self.live.mounts_busy)
        # Every timeout after the first call must shrink as the shared deadline advances.
        timeouts = [float(c[2]) for c in calls if c[:2] == ["timeout", "--kill-after=1"]]
        self.assertTrue(timeouts and all(t <= 2.0 for t in timeouts), timeouts)
        self.assertLess(timeouts[-1], timeouts[0], timeouts)


class RaidSafety(LiveTest):
    def test_live_name_must_belong_to_the_requested_uuid_even_on_undo(self):
        unit = "raid-data.service"
        first = "12345678:90abcdef:12345678:90abcdef"
        second = "12345678:90abcdef:12345678:90abcdee"
        for system, uuid in ((self.live.new, second), (self.live.old[0], first)):
            (system / "agos/mounts").write_text(unit + "\n")
            (system / "units" / unit).write_text(
                f"[Unit]\nX-Agos-Raid-UUID={uuid}\n[Service]\n"
                f"ExecStart=/bin/sh -c \"test -e /dev/md/data || mdadm --assemble --run /dev/md/data --uuid={uuid}\"\n"
            )
        exists = os.path.exists
        with patch("os.path.exists", side_effect=lambda p: str(p) == "/dev/md/data" or exists(p)), \
             patch.object(self.live, "run", return_value=f"MD_UUID={first}\n") as detail:
            for self.live.back in (False, True):
                self.live.checking = not self.live.back
                with self.assertRaisesRegex(ValueError, "/dev/md/data"):
                    self.live.mounts()
            self.assertEqual(detail.call_args.args[1:], ("--detail", "--export", "/dev/md/data"))
            detail.return_value = f"MD_UUID={second.upper()}\n"
            self.live.mounts()

    def test_running_array_found_via_sys_block_when_symlink_is_gone(self):
        unit = "raid-data.service"
        first = "12345678:90abcdef:12345678:90abcdef"
        second = "12345678:90abcdef:12345678:90abcdee"
        (self.live.new / "agos/mounts").write_text(unit + "\n")
        (self.live.new / "units" / unit).write_text(
            f"[Unit]\nX-Agos-Raid-UUID={second}\n[Service]\nExecStart=/bin/true\n"
        )
        exists = os.path.exists
        sys_block = self.root / "sys-block"
        (sys_block / "md0").mkdir(parents=True)
        self.live.SYS_BLOCK = sys_block
        with patch("os.path.exists", side_effect=lambda p: str(p) == "/dev/md0" or (str(p) != "/dev/md/data" and exists(p))), \
             patch.object(self.live, "run", return_value=f"MD_DEVNAME=data\nMD_UUID={first}\n"):
            self.live.checking = True
            with self.assertRaisesRegex(ValueError, "/dev/md/data"):
                self.live.mounts()


class SwapSafety(LiveTest):
    def setUp(self):
        super().setUp()
        self.directory = self.live.SWAP_DIR = self.root / "agos/swap"
        self.directory.parent.mkdir(mode=0o755)
        self.directory.mkdir(mode=0o700)
        self.target = self.directory / "swap-2g"
        self.config = self.live.new / "agos/swap"
        self.config.write_text(f"file {self.target} 2 test.swap\n")
        self.live.run = self.command
        self.live.active_swaps = set
        self.space = SimpleNamespace(f_blocks=100, f_bavail=80, f_frsize=2**30)
        self.statvfs = self.enterContext(patch("os.statvfs", return_value=self.space))

    def command(self, program, *args):
        if program == "systemctl":
            self.assertEqual(args, ("start", "test.swap"))
            return
        path = Path(args[-1])
        self.assertEqual(path.parent, self.directory)
        if program == "fallocate":
            with path.open("wb") as f:
                f.truncate(int(args[-2]))
        else:
            self.assertEqual(program, "mkswap")
            with path.open("r+b") as f:
                f.seek(os.sysconf("SC_PAGE_SIZE") - 10)
                f.write(b"SWAPSPACE2")

    def test_occupied_swap_and_stray_files_survive_apply_and_boot(self):
        stray = [self.directory.parent / "swap-notes", self.directory / "swap-2g.new",
                 self.directory / ".swap-2g.12345.deadbeefcafe.tmp", self.directory / "owned"]
        for file in stray:
            file.write_text("keep")
        for kind in ("different size", "same size", "link"):
            with self.subTest(kind=kind):
                self.target.unlink(missing_ok=True)
                if kind == "link":
                    self.target.symlink_to(stray[0])
                else:
                    self.target.write_text("keep")
                    if kind == "same size":
                        os.truncate(self.target, 2 * 2**30)
                for action in (self.live.swap, self.live.swap_boot):
                    with self.assertRaisesRegex(ValueError, "swap-2g"):
                        action()
                self.assertEqual(self.target.is_symlink(), kind == "link")
                with self.target.open("rb") as f:
                    self.assertEqual(f.read(4), b"keep")
        self.config.unlink()
        self.live.swap_boot()
        for file in stray:
            self.assertEqual(file.read_text(), "keep")

    def test_swap_directory_must_be_private_and_not_a_link(self):
        other = self.root / "other"
        self.directory.rename(other)
        self.directory.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "swap"):
            self.live.swap()
        self.directory.unlink()
        self.directory.mkdir(mode=0o755)
        with self.assertRaisesRegex(ValueError, "swap"):
            self.live.swap()
        self.assertEqual(stat.S_IMODE(self.directory.stat().st_mode), 0o755)

    def test_outside_path_is_never_created(self):
        outside = self.directory.parent / "swap-2g"
        self.config.write_text(f"file {outside} 2 test.swap\n")
        with self.assertRaisesRegex(ValueError, "outside"):
            self.live.swap()
        self.assertFalse(outside.exists())

    def test_peak_space_on_the_filesystem_holding_both_sizes(self):
        self.live.swap()
        self.config.write_text(f"file {self.directory}/swap-3g 3 new.swap\n")
        self.space.f_bavail = 27
        self.live.checking = True
        with self.assertRaisesRegex(ValueError, "25%"):
            self.live.swap()
        self.statvfs.assert_called_with(self.directory)
        self.assertTrue(self.target.exists())

    def test_cut_during_allocation_and_after_publication(self):
        for step in ("allocation", "publication"):
            with self.subTest(step=step):
                link = os.link

                def publish(src, dst, **kwargs):
                    if step == "publication":
                        link(src, dst, **kwargs)
                    os._exit(42)

                pid = os.fork()
                if not pid:
                    try:
                        with patch("os.link", publish):
                            self.live.swap()
                    finally:
                        os._exit(1)
                self.assertEqual(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), 42)
                self.live.swap_boot()
                self.assertEqual(list(self.directory.iterdir()), [self.target])
                self.assertEqual(stat.S_IMODE(self.target.stat().st_mode), 0o600)
                self.live.active_swaps = lambda: {str(self.target)}
                self.live.new, self.live.old = self.live.old[0], [self.live.new]
                self.live.swap_boot()
                self.assertTrue(self.target.exists())
                self.live.active_swaps = set
                self.live.swap_boot()
                self.assertFalse(self.target.exists())
                self.live.new, self.live.old = self.live.old[0], [self.live.new]

    def test_no_clobber_or_cleanup_of_a_lost_publication_race(self):
        def occupied(*args, **kwargs):
            self.target.write_text("keep")
            raise FileExistsError(str(self.target))

        with patch("os.link", occupied), self.assertRaises((ValueError, FileExistsError)):
            self.live.swap()
        self.config.unlink()
        self.live.swap_boot()
        self.assertEqual(self.target.read_text(), "keep")

    def test_replacing_an_owned_file_does_not_transfer_ownership(self):
        self.live.swap()
        replacement = self.directory / "new"
        replacement.write_text("keep")
        replacement.replace(self.target)
        self.config.unlink()
        self.live.swap_boot()
        self.assertEqual(self.target.read_text(), "keep")

    def test_malformed_swap_record_is_refused_and_valid_disk_activates_and_removes(self):
        self.config.write_text("disk /dev/disk/by-label/my swap dev-disk-by\\x2dlabel-my\\x20swap.swap\n")
        self.live.checking = True
        with self.assertRaisesRegex(ValueError, "swap"):
            self.live.swap()

        dev = "/dev/disk/by-label/swap_1"
        unit = "dev-disk-by\\x2dlabel-swap_1.swap"
        self.config.write_text(f"disk {dev} {unit}\n")
        self.live.checking = False
        exists = os.path.exists
        with patch("os.path.exists", side_effect=lambda p: str(p) == dev or exists(p)), \
             patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            self.live.swap()
            self.assertEqual(run.call_args.args[0][-2:], ["start", unit])

        self.live.old = [self.live.new]
        self.live.new = self.root / "empty"
        (self.live.new / "agos").mkdir(parents=True)
        (self.live.new / "units").mkdir()
        self.live.active_swaps = lambda: {dev}
        with patch("os.path.exists", side_effect=lambda p: str(p) == dev or exists(p)), \
             patch.object(self.live, "say") as say:
            self.live.swap()
        self.assertIn(dev, str(say.call_args_list))


if __name__ == "__main__":
    unittest.main()
