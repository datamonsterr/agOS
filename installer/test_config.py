import json
import subprocess
import tempfile
import unittest
from pathlib import Path

import config

KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + "B" * 42 + "E"


class Config(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.out = Path(tmp.name)
        self.answers = dict(version=1, name="desk", timezone="Asia/Ho_Chi_Minh",
                            ssh_keys=[], bundle=[], disk="/dev/disk/by-id/test")

    def generate(self, boot="uefi"):
        source = self.out / "answers.json"
        source.write_text(json.dumps(self.answers))
        return subprocess.run(["python3", "installer/config.py", source, boot, self.out,
                               "--schema", "schema"], capture_output=True, text=True)

    def test_minimal(self):
        run = self.generate()
        self.assertEqual(run.returncode, 0, run.stderr)
        text = (self.out / "config/machines.blood").read_text()
        self.assertIn("ssh: false", text)
        self.assertIn("boot: .Uefi", text)
        self.assertIn("packages: []", text)
        self.assertIn("services: []", text)
        self.assertIn("ssh_keys: []", text)
        for path in ("schema/ready.blood", "config/package.blood", "workspace.blood"):
            self.assertTrue((self.out / path).is_file(), path)

    def test_invalid(self):
        original, directory = self.answers, self.out
        for field, value in (("name", 'a"b'), ("name", "$desk"), ("name", "a\nb"),
                             ("timezone", 'UTC"'), ("timezone", "$zone"), ("timezone", "UTC\nx"),
                             ("disk", "/dev/"), ("disk", "/dev/../root"), ("disk", "/dev/a\nb"),
                             ("ssh_keys", ["key\nsecond"]), ("ssh_keys", [" "]), ("ssh_keys", [3]),
                             ("ssh_keys", [KEY[:60] + " the comment makes it long enough again"]),
                             ("ssh_keys", [KEY, "ssh-ed25519 AAAA" + "a" * 64]), ("name", "vm"),
                             ("bundle", ["missing"]), ("version", True), ("version", 2),
                             ("bundle", ["ssh"])):
            with self.subTest(field=field, value=value):
                self.out = Path(tempfile.mkdtemp(dir=directory))
                self.answers = original | {field: value}
                self.assertNotEqual(self.generate().returncode, 0)
                self.assertFalse((self.out / "config/machines.blood").exists())

    def test_quoted(self):
        self.assertEqual(config.quote('a"\n${x}\\'), r'"a\"\n$${x}\\"')

    def test_catalogue(self):
        items = [item for g in config.catalogue() for item in g["items"]]
        self.assertEqual(len(items), len({i["id"] for i in items}))
        for item in items:
            self.assertTrue(item["why"] and item["title"])
            self.assertIs(type(item["default"]), bool)
        self.answers.update(bundle=[i["id"] for i in items if i["default"]],
                            ssh_keys=[KEY + ' "${test}'])
        run = self.generate("bios")
        self.assertEqual(run.returncode, 0, run.stderr)
        text = (self.out / "config/machines.blood").read_text()
        self.assertIn('boot: .Bios { disk: "/dev/disk/by-id/test" }', text)
        self.assertIn('ssh: true', text)
        self.assertIn('tailscale()', text)
        self.assertIn('"claude-code"', text)
        self.assertNotIn('"gemini-cli"', text)
        result = subprocess.run(["bash", "nix/agos/evaluate.sh", self.out / "config"],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        [machine] = json.loads(result.stdout)
        self.assertEqual(machine["ssh_keys"], self.answers["ssh_keys"])
        self.assertEqual(machine["timezone"], self.answers["timezone"])
        self.assertEqual([s["name"] for s in machine["services"]],
                         ["tailscale", "goat2", "t3code", "orca"])


if __name__ == "__main__":
    unittest.main()
