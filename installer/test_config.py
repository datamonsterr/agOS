import json
import os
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
        self.assertIn("auto_update: true", text)
        self.assertIn("home: default_home()", text)
        self.assertIn('lfs: false', text)
        self.assertIn('name: "agos"', text)
        self.assertIn('name: "agos-box"', text)
        self.assertNotIn('name: "context7"', text)
        for path in ("schema/ready.blood", "config/package.blood", "workspace.blood"):
            self.assertTrue((self.out / path).is_file(), path)

    def test_zero_option_defaults_when_bundle_omitted(self):
        self.answers.pop("bundle")
        run = self.generate()
        self.assertEqual(run.returncode, 0, run.stderr)
        text = (self.out / "config/machines.blood").read_text()
        # No ssh_keys -> ssh off automatically, everything else on with auto_update: true.
        self.assertIn("ssh: false", text)
        self.assertIn("auto_update: true", text)
        self.assertIn("goat2()", text)
        self.assertIn("maker_agents()", text)
        self.assertIn("tailscale()", text)
        self.assertNotIn("t3code()", text)
        self.assertNotIn("orca()", text)
        for pkg in ("codex", "opencode", "deepseek-harness", "gemini-cli", "pi-coding-agent",
                    "qwen-code", "goose-cli", "aider-chat", "context7-mcp", "git", "git-lfs", "gh"):
            self.assertIn(f'"{pkg}"', text)
        self.assertIn('name: "context7"', text)
        self.assertIn('lfs: true', text)

    def test_invalid(self):
        original, directory = self.answers, self.out
        for field, value in (("name", 'a"b'), ("name", "$desk"), ("name", "a\nb"),
                             ("timezone", 'UTC"'), ("timezone", "$zone"), ("timezone", "UTC\nx"),
                             ("disk", "/dev/"), ("disk", "/dev/../root"), ("disk", "/dev/a\nb"),
                             ("ssh_keys", ["key\nsecond"]), ("ssh_keys", [" "]), ("ssh_keys", [3]),
                             ("ssh_keys", [KEY[:60] + " the comment makes it long enough again"]),
                             ("ssh_keys", [KEY, "ssh-ed25519 AAAA" + "a" * 64]), ("name", "vm"),
                             ("bundle", ["missing"]), ("version", True), ("version", 2),
                             ("auto_update", "yes"), ("bundle", ["ssh"])):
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
        self.assertIn('auto_update: true', text)
        self.assertIn('tailscale()', text)
        self.assertIn('goat2()', text)
        self.assertIn('maker_agents()', text)
        self.assertNotIn('t3code()', text)
        self.assertNotIn('orca()', text)
        self.assertIn('"codex"', text)
        self.assertIn('"deepseek-harness"', text)
        self.assertIn('"context7-mcp"', text)
        self.assertIn('"gemini-cli"', text)
        result = subprocess.run(["bash", "nix/agos/evaluate.sh", self.out / "config"],
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        [machine] = json.loads(result.stdout)
        self.assertEqual(machine["ssh_keys"], self.answers["ssh_keys"])
        self.assertEqual(machine["timezone"], self.answers["timezone"])
        self.assertTrue(machine["auto_update"])
        self.assertEqual([s["name"] for s in machine["services"]],
                         ["tailscale", "goat2", "maker-agents"])
        self.assertEqual([m["name"] for m in machine["home"]["agents"]["mcp"]],
                         ["context7", "agos", "agos-box"])
        self.assertTrue(machine["home"]["git"]["lfs"])

    def test_presets(self):
        """What the presets file keeps aligned with the catalogue."""
        presets = json.loads(Path("installer/presets.json").read_text())
        groups = config.catalogue()
        items = [item for g in groups for item in g["items"]]
        starts, languages = presets["start"], presets["languages"]
        self.assertEqual([list(languages)], [[i["id"] for i in g["items"]] for g in groups if g["title"] == "Languages"])
        self.assertEqual(starts[0]["id"], "recommended")
        self.assertEqual(starts[0]["items"], [i["id"] for i in items if i["default"]])
        self.answers["ssh_keys"] = [KEY]
        for start in starts:
            self.assertEqual(len(start["items"]), len(set(start["items"])))
            for language, needs in languages.items():
                with self.subTest(start=start["id"], language=language):
                    chosen = {*start["items"], language, *needs}
                    self.assertLessEqual(chosen, {i["id"] for i in items})
                    self.answers["bundle"] = sorted(chosen)
                    run = self.generate()
                    self.assertEqual(run.returncode, 0, run.stderr)
                    text = (self.out / "config/machines.blood").read_text()
                    for item in items:
                        for package in item["packages"]:
                            self.assertEqual(f'"{package}"' in text, item["id"] in chosen, package)


class Packages(unittest.TestCase):
    """The part of install-system.sh that gets the packages, with fake nix and nix-store binaries."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        for folder in ("bin", "base/agos/downloads", "store", "local"):
            (self.dir / folder).mkdir(parents=True)
        for name in ("claude-code-1", "other-tool-2"):
            (self.dir / f"store/{name}.drv").touch()
            (self.dir / f"base/agos/downloads/{name}").symlink_to(self.dir / f"store/{name}.drv")
        self.copies = ["/nix/store/git-1", "/nix/store/hello-2"]
        self.local = [str(self.dir / "local/local-pkg-1")]
        Path(self.local[0]).touch()
        self.own = ["/nix/store/claude-code-1", "/nix/store/other-tool-2"]
        self.recipes = [str(self.dir / f"store/{name}.drv") for name in ("claude-code-1", "other-tool-2")]

    def install(self, packages, fails="-", code=0):
        """The exit code, the steps that it says, and what nix-store and nix copy were asked for."""
        calls = self.dir / "calls"
        copied = self.dir / "copied"
        calls.unlink(missing_ok=True)
        copied.unlink(missing_ok=True)
        nix_store = self.dir / "bin/nix-store"
        nix_store.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$*" >>"$CALLS"\necho /nix/store/noise\n[[ $* != *"$FAILS"* ]] || exit "$CODE"\n')
        nix_store.chmod(0o755)
        nix_bin = self.dir / "bin/nix"
        nix_bin.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$*" >>"$COPIED"\n')
        nix_bin.chmod(0o755)
        script = Path("installer/install-system.sh").read_text()
        part = script[script.index('echo "step packages"'):script.index("# compose reads the package trees")]
        run = subprocess.run(["bash", "-euo", "pipefail", "-c", part], capture_output=True, text=True, env={
            "PATH": f"{self.dir}/bin:{os.environ['PATH']}", "CALLS": str(calls), "COPIED": str(copied),
            "FAILS": fails, "CODE": str(code), "root": "/mnt", "base": str(self.dir / "base"),
            "packages": "\n".join(packages)})
        asked = []
        for call in calls.read_text().splitlines() if calls.exists() else []:
            options, _, paths = call.partition(" --realise ")
            self.assertEqual(options, "--store /mnt --extra-substituters auto?trusted=1")
            asked.append(paths.split())
        local_copied = copied.read_text().splitlines() if copied.exists() else []
        return run.returncode, run.stdout.splitlines(), asked, local_copied

    PACKAGES = ["step packages", "progress 45 Installing tools"]
    ALL = [*PACKAGES, "step system", "progress 80 Making the system"]

    def test_never_copies_beside_a_recipe(self):
        """Nix can hang forever when one process does both."""
        mixed = [self.copies[0], self.own[0], self.copies[1], self.own[1]]
        code, said, asked, local_copied = self.install(mixed)
        for paths in asked:
            self.assertEqual(len({path.endswith(".drv") for path in paths}), 1, f"one process gets {paths}")
        self.assertEqual((code, said, asked, local_copied), (0, self.ALL, [self.copies, self.recipes], []))

    def test_local_paths_copy_offline_without_realise(self):
        code, said, asked, local_copied = self.install(self.local)
        self.assertEqual((code, said, asked), (0, self.ALL, []))
        self.assertEqual(local_copied, [f"copy --quiet --no-check-sigs --to /mnt {self.local[0]}"])

    def test_only_one_kind_or_none(self):
        for packages, asked in ((self.copies, [self.copies]), (self.own, [self.recipes]), ([], [])):
            with self.subTest(packages=packages):
                self.assertEqual(self.install(packages), (0, self.ALL, asked, []))

    def test_a_failure_stops_the_install(self):
        for fails, asked in (("hello-2", [self.copies]), ("other-tool-2.drv", [self.copies, self.recipes])):
            for code in (1, 102):
                with self.subTest(fails=fails, code=code):
                    self.assertEqual(self.install(self.copies + self.own, fails, code), (code, self.PACKAGES, asked, []))


if __name__ == "__main__":
    unittest.main()
