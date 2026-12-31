"""No SSH or block devices. The destructive tests run only in dev/vm test remote."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import config
from over_ssh.files import inventory, load_rules
from over_ssh.plan import answers, reasons, target, verify_config, verify_space


def ready():
    return dict(
        user="dat", name="studio", timezone="Etc/UTC", arch="x86_64", firmware="bios",
        home="/home/dat", root_fs="ext4", root_uuid="abcd-123", boot_type="part",
        boot_fs="ext4", boot_free=1024**3, root_free=9 * 1024**3, grub=True, resets=True,
        serial="test1", disk="/dev/disk/by-id/virtio-test1", size=40 * 1024**3, safe_disk=True,
        root_disks=1, sector=512, unique=True, encrypted=False, secure_boot=False, nic="eth0",
        wifi=False, dhcp=True, mem=7530, filesystems=[], problems=[],
        host_key="ssh-ed25519 test", keys=["ssh-ed25519 test"], tailnet=False, goat2=False,
    )


class Plan(unittest.TestCase):
    def test_refuse_at_once(self):
        self.assertEqual(reasons(ready()), [])
        facts = dict(ready(), root_disks=2, disk="", serial="", root_fs="btrfs", mem=6092,
                     grub=False, resets=False, boot_type="lvm", secure_boot=True, encrypted=True,
                     wifi=True, dhcp=False, keys=[], host_key="", boot_free=0, root_free=0)
        found = " ".join(reasons(facts))
        for phrase in ("one disk", "by-id", "serial", "ext4", "8 GB", "GRUB", "one-shot",
                       "Secure Boot", "encrypted", "wired", "DHCP", "key", "/boot", "root"):
            with self.subTest(reason=phrase):
                self.assertIn(phrase, found)

    def test_disk_and_memory(self):
        self.assertFalse(reasons(dict(ready(), root_fs="xfs", mem=7835)))
        for change in (dict(unique=False), dict(size=10**9), dict(safe_disk=False),
                       dict(home="/"), dict(arch="aarch64"), dict(sector=4096)):
            self.assertTrue(reasons(dict(ready(), **change)))
        self.assertTrue(reasons(ready(), "another-serial"))
        self.assertFalse(reasons(ready(), "test1"))
        with self.assertRaisesRegex(ValueError, "memory"):
            verify_space(1024**3, 2 * 1024**3)

    def test_address_is_data(self):
        self.assertEqual(target("dat@studio"), ("dat", "studio"))
        for bad in ("", "dat@", "-F@studio", "dat@-oPort=1", "dat@foo;echo", "dat@here\n", "a@b@c", "a/../../b@c"):
            with self.assertRaises(ValueError):
                target(bad)

    def test_bundle_and_old_home(self):
        facts = ready()
        selected = answers(facts)
        self.assertIn("ssh", selected["bundle"])
        self.assertIn("codex", selected["bundle"])
        self.assertNotIn("tailscale", selected["bundle"])
        self.assertNotIn("goat2", selected["bundle"])
        facts.update(goat2=True, tailnet=True)
        selected = answers(facts)
        self.assertIn("goat2", selected["bundle"])
        self.assertIn("tailscale", selected["bundle"])
        self.assertIn("L /home/dat - - - - /home/agent", config.machine(selected, "bios"))
        self.assertNotIn("/home/agent -", config.machine(answers(dict(facts, user="agent")), "bios"))
        with self.assertRaises(ValueError):
            config.machine(dict(selected, old_user="../../bad"), "uefi")

    def test_finished_config_must_still_get_us_in(self):
        facts = ready()
        machine = dict(name="studio", ssh=True, ssh_keys=facts["keys"], boot={"Bios": {"disk": facts["disk"]}},
                       files=[dict(path="/etc/tmpfiles.d/agos-old-home.conf", text="L /home/dat - - - - /home/agent\n")],
                       services=[])
        verify_config(facts, [machine])
        for change in (dict(ssh=False), dict(ssh_keys=[]), dict(name="wrong"), dict(boot="Uefi"), dict(files=[])):
            with self.assertRaises(ValueError):
                verify_config(facts, [dict(machine, **change)])
        for change in (dict(goat2=True), dict(tailnet=True)):
            with self.assertRaises(ValueError):
                verify_config(dict(facts, **change), [machine])


class Files(unittest.TestCase):
    def test_one_rule_per_reason(self):
        rules = load_rules()
        self.assertTrue(rules)
        for action, pattern, reason in rules:
            self.assertIn(action, ("first", "replace", "cache"))
            self.assertTrue(pattern and reason.strip())

    def test_work_wins_even_inside_a_cache(self):
        with TemporaryDirectory() as tmp:
            home = Path(tmp)
            contents = {
                ".goat2/threads.sqlite": "first", ".local/share/goat2-host/state": "first",
                ".ssh/private": "first", ".config/gh/hosts.yml": "first", ".codex/auth.json": "first",
                ".claude/.credentials.json": "first", ".claude.json": "first", ".gitconfig": "home",
                ".cache/junk": "cache", ".npm/_cacache/index": "cache", "web/node_modules/pkg": "cache",
                "tagged/entry": "cache", "invalid/entry": "home", ".cache/proj/.git/HEAD": "home",
                ".cache/proj/file": "home", ".cache/proj/.env": "home", "tagged/.env.local": "home",
                ".cache/worktree/.git": "home", ".cache/worktree/ignored": "home",
                "web/node_modules/edit/.git/index": "home", "web/node_modules/edit/src": "home",
                "repo/.git/HEAD": "home", "repo/node_modules/manually-edited": "home",
                ".local/bin/claude": "replace", ".config/systemd/user/goat2-host.service": "replace",
                ".config/systemd/user/my.service": "first", "plain/with\nnewline": "home",
            }
            for path in contents:
                (home / path).parent.mkdir(parents=True, exist_ok=True)
                (home / path).write_text("fixture")
            (home / "tagged/CACHEDIR.TAG").write_text("Signature: 8a477f597d28d172789f06886806bc55\n")
            (home / "invalid/CACHEDIR.TAG").write_text("wrong")
            (home / "outside").symlink_to("/")
            (home / "cycle").symlink_to(home)
            (home / ".cache/link").symlink_to("../repo")
            got = {name: action for action, name, _ in inventory(home, load_rules())}
            for path, choice in contents.items():
                with self.subTest(path=path):
                    self.assertEqual(got[path], choice)
            self.assertEqual(got["outside"], "home")
            self.assertNotIn("cycle/.ssh/private", got)
            self.assertNotIn("outside/etc/passwd", got)


if __name__ == "__main__":
    unittest.main()
