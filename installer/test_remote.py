"""What an install over SSH decides: which files go where, when it refuses, and which config it takes.
No SSH and no disks. The VMs are in dev/tests/remote.py."""

from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "over_ssh"))
import config  # noqa: E402
import files  # noqa: E402
import plan  # noqa: E402
import probe  # noqa: E402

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
        user="dat", name="studio", timezone="Etc/UTC", arch="x86_64", firmware="bios", system="Debian", model="Disk", home="/home/dat", home_is_folder=True,
        root_fs="ext4", root_uuid="abcd-123", boot_type="part", boot_fs="ext4", boot_free=1024**3, root_free=9 * 1024**3, grub=True, resets=True, serial="test1",
        disk="/dev/disk/by-id/virtio-test1", size=40 * 1024**3, internal=True, arrays=[], root_disks=1, sector=512, unique=True, encrypted=False, secure_boot=False,
        nic="eth0", wifi=False, virtual=False, dhcp=True, mem=7600, filesystems=[], problems=[], others=[], also_agos=[], host_key="ssh-ed25519 test", keys=[KEY],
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
        self.assertEqual(plan.target("dat@studio"), ("dat", "studio"))
        for bad in ("", "dat", "dat@", "-F@studio", "dat@-oPort=1", "dat@foo;echo", "dat@here\n", "a@b@c", "a/../../b@c"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                plan.target(bad)

    def test_the_plan_names_every_kind_of_file(self):
        found = {action: [[f"/of-{action}", 5 * 1000**2, 1]] for action in files.ACTIONS}
        text = "\n".join(plan.describe(dict(ready(), files=found, tailscale=True, others=["/dev/sdb (Other, 500 GB)"])))
        for phrase in ("serial number test1", "studio", "/of-first", "/of-home", "/of-again", "/of-kept", "/of-gone", "/dev/sdb", "Tailscale is not signed in"):
            self.assertIn(phrase, text)

    def test_programs_and_old_home(self):
        selected = plan.answers(ready(), config.catalogue())
        self.assertIn("codex", selected["bundle"])
        self.assertFalse({"tailscale", "goat2"} & set(selected["bundle"]))
        selected = plan.answers(dict(ready(), goat2=True, tailscale=True, tailnet=True), config.catalogue())
        self.assertLessEqual({"tailscale", "goat2"}, set(selected["bundle"]))
        self.assertIn("L /home/dat - - - - /home/agent", config.machine(selected, "bios"))
        self.assertNotIn("/home/agent -", config.machine(dict(selected, old_user="agent"), "bios"))
        with self.assertRaises(ValueError):
            config.machine(dict(selected, old_user="../../bad"), "uefi")

    def test_own_config_must_still_let_us_in(self):
        facts = ready()
        link = dict(path="/etc/tmpfiles.d/agos-old-home.conf", text="L /home/dat - - - - /home/agent\n")
        machine = dict(name="studio", ssh=True, ssh_keys=[KEY + " me@pc"], boot={"Bios": {"disk": facts["disk"]}}, files=[link], services=[])
        self.assertEqual(plan.wrong_config(facts, [machine]), [])
        self.assertTrue(plan.wrong_config(facts, [machine, machine]))
        for change in (dict(ssh=False), dict(ssh_keys=[]), dict(name="wrong"), dict(boot="Uefi"), dict(files=[])):
            with self.subTest(change=change):
                self.assertEqual(len(plan.wrong_config(facts, [dict(machine, **change)])), 1)
        for change in (dict(goat2=True), dict(tailnet=True)):
            with self.subTest(change=change):
                self.assertEqual(len(plan.wrong_config(dict(facts, **change), [machine])), 1)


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
            ".goat2/threads.sqlite": "first", ".goat2/worktrees/task/node_modules/x": "first", ".local/share/goat2-host/state": "first",
            ".local/share/goat2-host/versions/1/bin": "again", ".ssh/private": "first", ".config/gh/hosts.yml": "first", ".codex/auth.json": "first",
            ".claude.json": "first", ".local/bin/claude": "again", ".local/bin/mine": "home", ".config/systemd/user/goat2-host.service": "again",
            ".config/systemd/user/default.target.wants/goat2-host.service": "again", ".config/systemd/user/my.service": "first",
            ".cache/junk": "again", ".npm/_cacache/index": "again", "web/node_modules/pkg": "again", "tagged/entry": "again", "invalid/entry": "home",
            ".cache/proj/.git/HEAD": "home", ".cache/proj/file": "home", ".cache/proj/.env": "home", "tagged/.env.local": "home", ".cache/worktree/.git": "home",
            ".cache/worktree/ignored": "home", "web/node_modules/edit/.git/index": "home", "web/node_modules/edit/src": "home", "repo/.git/HEAD": "home",
            "repo/node_modules/edited": "home", "plain/with\nnewline": "home", "outside": "home",
            "/usr/bin/ls": "gone", "/usr/local/bin/mine": "kept", "/usr/src/fix/.git/HEAD": "kept", "/usr/src/fix/file": "kept", "/etc/fstab": "kept",
            "/var/lib/docker/overlay2/x": "gone", "/var/lib/docker/volumes/db/_data": "kept", "/home/other/node_modules/x": "kept", "/srv/app/.env": "kept",
        }  # fmt: skip
        with TemporaryDirectory() as root:
            home = Path(root, "home/dat")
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
            rules = files.Rules(RULES, "/home/dat")
            found = {path: action for action, path, _ in files.walk(root, rules)}
            for path, action in expected.items():
                with self.subTest(path=path):
                    self.assertEqual(found[path if path.startswith("/") else f"/home/dat/{path}"], action)
            self.assertFalse([p for p in found if p.startswith(("/home/dat/cycle/", "/home/dat/outside/", "/.agos-remote"))])
            # The probe looks at the real root, and calls it "".
            self.assertTrue(next(files.walk("", rules)))
            # Each file is in the plan, once.
            sums = files.summarize(root, rules)
            self.assertEqual(sum(n for groups in sums.values() for _, n in groups.values()), sum(not Path(root + p).is_dir() or Path(root + p).is_symlink() for p in found))


if __name__ == "__main__":
    unittest.main()
