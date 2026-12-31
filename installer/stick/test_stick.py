"""Tests of the rules and the flow, without a disk and without a network: python3 -m unittest."""

import base64
import contextlib
import json
import os
import pathlib
import tempfile
import threading
import time
import unittest

import disks
import flow
import install
import net
import saved
import sizes

GB = disks.GB
BUNDLE = [{"title": "Access", "items": [{"id": "ssh", "packages": []}, {"id": "claude-code", "packages": ["claude-code"]}]}]
KEY = "ssh-ed25519 " + base64.b64encode(b"\0\0\0\x0bssh-ed25519\0\0\0\x20" + b"k" * 32).decode()


def disk(name, size=500 * GB, parts=(), **more):
    children = [{"name": f"{name}{i}", "path": f"/dev/{name}{i}", "type": "part", **p} for i, p in enumerate(parts, 1)]
    return {"name": name, "path": f"/dev/{name}", "type": "disk", "size": size, "rm": False, "ro": False, "children": children, **more}


STICK = disk("sdb", 32 * GB, [{"label": "AGOS-INSTALL", "mountpoints": ["/iso"]}, {}, {"label": "AGOS-STICK"}], tran="usb", rm=True, label="AGOS-INSTALL")
NVME = disk("nvme0n1", 1000 * GB, tran="nvme", vendor=None, model="Samsung SSD 980", serial="S1")
WINDOWS = disk("sda", 256 * GB, [{"fstype": "vfat"}, {"parttypename": "Microsoft reserved"}, {"fstype": "BitLocker"}], tran="sata")
AGOS = disk("sda", parts=[{"label": "AGOS-BOOT", "fstype": "vfat"}, {"label": "agos-root", "fstype": "xfs"}], tran="sata")


class Disks(unittest.TestCase):
    def names(self, *found):
        return [d["device"] for d in disks.internal(found)]

    def test_never_offers_the_stick(self):
        self.assertEqual(self.names(STICK, NVME), ["/dev/nvme0n1"])
        self.assertEqual(self.names(STICK), [])
        # Some USB bridges call themselves an internal disk.
        self.assertEqual(self.names({**STICK, "tran": "sata", "rm": False}), [])
        self.assertEqual(self.names({**disk("sda"), "label": "AGOS-INSTALL"}), [])

    def test_only_internal_disks(self):
        self.assertEqual(self.names(disk("sdc", tran="usb"), disk("sdd", rm=True), disk("sde", ro=True), disk("sr0", type="rom")), [])
        self.assertEqual(self.names(disk("mmcblk0", tran="mmc", card="SD"), disk("mmcblk1boot0"), disk("zram0"), disk("loop1"), disk("sdf", size=0)), [])
        self.assertEqual(self.names(disk("mmcblk1", tran="mmc", card="MMC"), disk("vda", tran="virtio")), ["/dev/mmcblk1", "/dev/vda"])

    def test_says_what_is_on_it(self):
        self.assertIsNone(disks.content(NVME))
        self.assertEqual(disks.content(WINDOWS), "Windows, 3 partitions")
        self.assertEqual(disks.content(AGOS), "agOS")
        self.assertEqual(disks.content(disk("sda", fstype="isw_raid_member")), "a part of a RAID")
        self.assertEqual(disks.content(disk("sda", parts=[{"fstype": "vfat"}, {"fstype": "crypto_LUKS"}])), "encrypted data, 2 partitions")
        self.assertEqual(disks.content(disk("sda", parts=[{"fstype": "exfat"}])), "files (exfat), 1 partition")
        self.assertEqual(disks.content(disk("sda", parts=[{}])), "partitions that no program here knows, 1 partition")
        self.assertEqual(disks.content(disk("sda", written=True)), "data that no program here knows")
        self.assertIsNone(disks.content(disk("sda", parts=[{"label": "agos-root", "partlabel": "agos-new", "fstype": "xfs"}])))

    def test_an_empty_disk_has_only_zeros(self):
        with tempfile.NamedTemporaryFile() as file:
            size = 1 << 30
            file.truncate(size)
            self.assertFalse(disks.is_written(file.name, size))
            # A new and empty list of partitions.
            os.pwrite(file.fileno(), b"EFI PART", 512)
            os.pwrite(file.fileno(), b"EFI PART", size - 512)
            self.assertFalse(disks.is_written(file.name, size))
            for start in range(0, size, 8 << 20):
                os.pwrite(file.fileno(), os.urandom(1 << 20), start)
            self.assertTrue(disks.is_written(file.name, size))
        self.assertTrue(disks.is_written("/no/such/disk", 1 << 30))

    def plan(self, *found, erase=False):
        return disks.plan(disks.internal(found), erase)

    def test_erases_by_itself_only_one_empty_disk(self):
        self.assertEqual((self.plan(STICK, NVME)["do"], self.plan(STICK, NVME)["seconds"]), ("start", 10))
        self.assertEqual(self.plan(STICK, WINDOWS), {"do": "ask"})
        self.assertEqual(self.plan(STICK, NVME, disk("sdc", tran="sata")), {"do": "ask"})
        self.assertEqual(self.plan(STICK, NVME, disk("sdc", 8 * GB)), {"do": "ask"})
        self.assertEqual(self.plan(STICK, disk("sda", written=True)), {"do": "ask"})

    def test_erases_data_only_when_the_owner_said_so(self):
        self.assertEqual(self.plan(STICK, WINDOWS, erase=True)["seconds"], 30)
        self.assertEqual(self.plan(STICK, WINDOWS, NVME, erase=True), {"do": "ask"})

    def test_never_installs_agos_again_by_itself(self):
        for found in ([AGOS], [AGOS, NVME]):
            self.assertEqual(self.plan(STICK, *found, erase=True), {"do": "nothing", "why": "agos"})

    def test_no_disk(self):
        self.assertEqual(self.plan(STICK)["why"], "no-disk")
        self.assertEqual(self.plan(STICK, disk("sda", 8 * GB))["why"], "no-disk")
        self.assertTrue(disks.raid_hides_disks(["0x030000", "0x010400"]))
        self.assertFalse(disks.raid_hides_disks(["0x010601", "0x010802"]))


@contextlib.contextmanager
def same(folder):
    yield folder


class Saved(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.folder = f"{self.root}/agos"
        self.stick = saved.Stick(lambda writable: same(self.root))
        self.answers = {"version": 1, "name": "agos-1", "timezone": "UTC", "ssh_keys": [KEY], "bundle": ["ssh"]}

    def load(self):
        return self.stick.load({"ssh", "claude-code"})

    def put(self, text, name="answers.json"):
        os.makedirs(self.folder, exist_ok=True)
        pathlib.Path(f"{self.folder}/{name}").write_text(text)

    def test_a_new_stick(self):
        self.assertEqual((self.load()["answers"], self.load()["problem"]), (None, None))

    def test_saves_and_loads(self):
        self.stick.save(self.answers, None)
        self.assertEqual(self.load()["answers"], {**self.answers, "erase_without_asking": False})

    def test_written_by_hand(self):
        self.put('\ufeff{"version": 1, "bundle": ["claude-code"]}')
        self.assertEqual(self.load()["answers"]["name"], "agos-1")

    def test_says_what_is_wrong(self):
        for text, says in (
            ('{"version": 1, "bund', "half written"),
            ("", "half written"),
            ("[]", "not a list of answers"),
            ('{"version": 2}', "version"),
            ('{"version": 1}', "bundle is missing"),
            ('{"version": 1, "bundle": ["vim"]}', "does not know 'vim'"),
            ('{"version": 1, "bundle": ["ssh"]}', "ssh_keys has no key"),
            ('{"version": 1, "bundle": [], "name": "My PC"}', "a name has"),
            ('{"version": 1, "bundle": [], "timezone": "../../x y"}', "timezone"),
            ('{"version": 1, "bundle": [], "ssh_keys": ["ssh-ed25519 AAAA"]}', "not an SSH public key"),
        ):
            self.put(text)
            found = self.load()
            self.assertIsNone(found["answers"], text)
            self.assertIn(says, found["problem"], text)

    def test_a_stick_that_is_pulled_out_while_it_writes(self):
        """After each step, there is the old or the new file."""
        self.stick.save(self.answers, None)
        steps, real = [], (os.replace, os.fsync)

        class Pulled(Exception):
            pass

        for last in range(4):
            for name in ("replace", "fsync"):
                steps.append((name, last))
        for name, last in steps:
            calls = iter(range(100))

            def cut(*args, _real=dict(zip(("replace", "fsync"), real, strict=True))[name], _calls=calls, _last=last):
                if next(_calls) == _last:
                    raise Pulled
                return _real(*args)

            setattr(os, name, cut)
            try:
                with contextlib.suppress(Pulled):
                    saved.write(self.folder, "answers.json", saved.dump({**self.answers, "name": f"new-{last}"}))
            finally:
                os.replace, os.fsync = real
            self.assertIsNotNone(self.load()["answers"], (name, last))
        # FAT can lose the old name before it has the new one.
        os.rename(f"{self.folder}/answers.json", f"{self.folder}/answers.json.new")
        self.assertIsNotNone(self.load()["answers"])

    def test_secrets_stay_only_when_the_owner_said_so(self):
        self.stick.save(self.answers, {"tailscale_key": "tskey-test"})
        self.assertEqual(self.load()["secrets"], {"tailscale_key": "tskey-test"})
        self.stick.save(self.answers, None)
        self.assertEqual(self.load()["secrets"], {})
        self.assertNotIn(b"tskey-test", b"".join(p.read_bytes() for p in pathlib.Path(self.root).rglob("*") if p.is_file()))

    def test_names(self):
        self.stick.installed({"name": "agos-1"})
        self.stick.installed({"name": "agos-2"})
        self.stick.installed({"name": "agos-2", "installed": "again"})
        self.assertEqual([m["name"] for m in self.load()["machines"]], ["agos-1", "agos-2"])
        self.assertEqual(saved.next_name("agos-1", {"agos-1", "agos-2"}), "agos-3")
        self.assertEqual(saved.next_name("agos-1", set()), "agos-1")
        self.assertEqual(saved.next_name("box", {"box"}), "box-1")
        self.assertEqual(saved.next_name("7", {"7"}), "agos-1")
        saved.check_name(saved.next_name("a" * 63, {"a" * 63}))

    def test_keys_on_the_stick(self):
        os.makedirs(self.folder)
        pathlib.Path(f"{self.root}/id.pub").write_text(KEY + " me@laptop\nnot a key\n")
        pathlib.Path(f"{self.root}/._id.pub").write_text(KEY)
        self.assertEqual(self.load()["keys"], [{"file": "id.pub", "key": KEY + " me@laptop"}])


class Net(unittest.TestCase):
    def test_wifi_file(self):
        self.assertEqual(net.psk_file("Home 5G", "secret-word"), ("Home 5G.psk", "[Security]\nPassphrase=secret-word\n"))
        self.assertEqual(net.psk_file("Nhà", " a\\bcdefg")[0], "=" + "Nhà".encode().hex() + ".psk")
        self.assertEqual(net.psk_file("x", " a\\bcdefg")[1], "[Security]\nPassphrase=\\sa\\\\bcdefg\n")
        self.assertEqual(net.psk_file("../x", "")[0], "=2e2e2f78.open")
        with self.assertRaises(saved.Bad):
            net.psk_file("x", "short")

    def test_only_root_reads_the_password(self):
        with tempfile.TemporaryDirectory() as folder:
            file = net.write_wifi(folder, "x", "12345678")
            self.assertEqual(os.stat(file).st_mode & 0o777, 0o600)

    def test_key(self):
        shown = net.show_key(KEY + " me@laptop")
        self.assertEqual((shown["type"], shown["comment"]), ("ssh-ed25519", "me@laptop"))
        self.assertRegex(shown["fingerprint"], r"^SHA256:[A-Za-z0-9+/]{43}$")
        with self.assertRaises(saved.Bad):
            net.show_key("ssh-rsa " + KEY.split()[1])

    def test_zone(self):
        table = "# comment\nVN\t+1045+10640\tAsia/Ho_Chi_Minh\nUS\t+404251-0740023\tAmerica/New_York\tEastern\n"
        self.assertEqual(net.first_zone(table, "VN"), "Asia/Ho_Chi_Minh")
        self.assertIsNone(net.first_zone(table, "XX"))


class Sizes(unittest.TestCase):
    def test_reads_the_index_and_the_cache(self):
        self.assertEqual(sizes.paths_of(["a\t/s/1 /s/2\tprog\n", "b\t/s/3\t\n"], {"a"}), {"a": ["/s/1", "/s/2"]})
        self.assertEqual(sizes.read_narinfo("StorePath: x\nFileSize: 12\nReferences: a b\n"), (12, ["a", "b"]))


class Computer:
    """A machine for the tests of the flow. It remembers what was erased."""

    firmware = "uefi"
    expected = (install.Failed, net.NoNetwork)

    def __init__(self, root, *found):
        self.stick = saved.Stick(lambda writable: same(root))
        self.found, self.online, self.breaks = list(found), True, None
        self.installed, self.wifi, self.restarts = [], [], []

    memory = staticmethod(lambda: 8 << 30)
    addresses = staticmethod(lambda: ["10.0.0.2"])
    zone = staticmethod(lambda: "Asia/Ho_Chi_Minh")
    correct_clock = staticmethod(lambda right: False)
    probe = staticmethod(time.time)

    def scan(self):
        return disks.internal([STICK, *self.found]), False

    def has_address(self):
        return self.online

    def names_in_use(self, names):
        return {"agos-3"} & set(names)

    def connect(self, ssid, password):
        self.wifi.append((ssid, password))
        self.online = True

    def install(self, answers, secrets, shown, step, progress, log):
        step("Erase the disk")
        log("the key is tskey-test and the word is wifi-password")
        if self.breaks:
            raise install.Failed(self.breaks)
        self.installed.append((answers, secrets))
        return True

    def restart(self, left, stopped):
        self.restarts.append((left(), stopped))


class Install(unittest.TestCase):
    def setUp(self):
        self.addCleanup(setattr, disks, "scan", disks.scan)
        self.shown = disks.describe(disk("sda", model="A", serial="S1"))

    def look(self, *found):
        disks.scan = lambda: [STICK, *found]
        return install.look_once_more(self.shown)

    def test_looks_at_the_disk_once_more(self):
        self.assertEqual(self.look(disk("sda", model="A", serial="S1")), ("/dev/sda", []))
        for now in (
            [],
            [disk("sda", model="A", serial="S2")],
            [disk("sda", 400 * GB, model="A", serial="S1")],
            [disk("sda", model="A", serial="S1", tran="usb")],
            [{**STICK, "name": "sda", "path": "/dev/sda", "serial": "S1", "model": "A"}],
        ):
            with self.assertRaises(install.Failed):
                self.look(*now)

    def erased(self, *others):
        """What prepare() clears before it stops at the new partitions."""
        done = []

        def run(*command, text=None):
            if command[0] == "sfdisk":
                raise install.Failed("the end of this test")
            done.append(command)
            return json.dumps({"blockdevices": [{"path": "/dev/sda"}]})

        self.addCleanup(setattr, install, "run", install.run)
        self.addCleanup(setattr, install, "unmount", install.unmount)
        install.run, install.unmount = run, lambda: None
        disks.scan = lambda: [STICK, disk("sda", model="A", serial="S1"), *others]
        with self.assertRaises(install.Failed) as error:
            install.prepare(self.shown, "uefi", lambda name: None)
        return [c[-1] for c in done if c[0] == "wipefs"], str(error.exception)

    def test_two_disks_with_the_labels_of_agos(self):
        """The system finds its partitions by label, so it could start from the other disk."""
        finished = [{"label": "agos-boot", "partlabel": "agos-boot"}, {"label": "agos-root", "partlabel": "agos-root"}]
        for other in (
            disk("sdc", 1000 * GB, finished, model="Old", tran="sata"),
            disk("sdc", 1000 * GB, finished[:1], model="Old"),
            disk("sdc", 1000 * GB, [{"label": "AGOS-BOOT"}], model="Old"),
            disk("sdc", 1000 * GB, finished, model="Old", tran="usb"),
        ):
            erased, says = self.erased(other)
            self.assertEqual(erased, [])
            self.assertIn("Old, 1.0 TB, has agOS too", says)
        self.assertEqual(self.erased(WINDOWS | {"path": "/dev/sdd"})[0], ["/dev/sda"])
        # This one was cut off, so it was given up already.
        cut_off = disk("sdc", parts=[{}, finished[0], {"label": "agos-root", "partlabel": "agos-new"}])
        self.assertEqual(self.erased(cut_off)[0], ["/dev/sdc2", "/dev/sdc3", "/dev/sda"])

    def test_the_tailscale_key_only_for_tailscale(self):
        self.addCleanup(setattr, install, "ROOT", install.ROOT)
        for bundle, wanted in (["ssh"], False), (["ssh", "tailscale"], True):
            install.ROOT = tempfile.mkdtemp()
            install.write_secrets({"tailscale_key": "tskey-test"}, bundle)
            key = pathlib.Path(install.ROOT, "var/lib/tailscale/authkey")
            self.assertEqual(key.exists(), wanted)
        self.assertEqual((key.read_text(), key.stat().st_mode & 0o777), ("tskey-test\n", 0o600))

    def test_a_wrong_configuration_erases_nothing(self):
        def run(*command, text=None):
            raise install.Failed("Europe/Berlinn is not a time zone")

        for name, value in (("run", run), ("prepare", lambda *_: self.fail("the disk was erased"))):
            self.addCleanup(setattr, install, name, getattr(install, name))
            setattr(install, name, value)
        with self.assertRaises(install.Failed) as error:
            install.install({"bundle": []}, {}, self.shown, lambda name: None, None, print)
        self.assertIn("Berlinn", str(error.exception))


class Flow(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        # The seconds of a countdown pass faster.
        real = disks.plan
        self.addCleanup(setattr, disks, "plan", real)
        disks.plan = lambda *a: {**(p := real(*a)), **({"seconds": p["seconds"] / 50} if "seconds" in p else {})}

    def flow(self, *found, answers=None, secrets=None, machines=(), online=True):
        folder = pathlib.Path(self.root) / "agos"
        folder.mkdir(exist_ok=True)
        if answers is not None:
            (folder / "answers.json").write_text(json.dumps({"version": 1, "ssh_keys": [KEY], "bundle": ["ssh"], **answers}))
        if secrets:
            (folder / "secrets.json").write_text(json.dumps(secrets))
        (folder / "machines.json").write_text(json.dumps({"machines": [{"name": n} for n in machines]}))
        self.machine = Computer(self.root, *found)
        self.machine.online = online
        run = flow.Flow(self.machine, BUNDLE)
        threading.Thread(target=run.start, daemon=True).start()
        return run

    def wait(self, run, screen):
        end = time.monotonic() + 10
        while run.screen != screen:
            self.assertLess(time.monotonic(), end, f"{run.screen}, not {screen}")
            time.sleep(0.01)
        return run.state()

    def test_the_first_machine(self):
        run = self.flow(WINDOWS)
        shown = self.wait(run, "form")
        self.assertEqual(shown["name"], "agos-1")
        with self.assertRaises(saved.Bad):
            run.begin({"disk": "/dev/sda", "bundle": ["ssh"], "ssh_keys": []})
        self.assertEqual(self.machine.installed, [])
        run.begin({"name": "first", "disk": "/dev/sda", "timezone": "UTC", "bundle": ["ssh"], "ssh_keys": [KEY], "tailscale_key": "tskey-test"})
        shown = self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["disk"], "/dev/sda")
        on_stick = json.loads(pathlib.Path(self.root, "agos/answers.json").read_text())
        self.assertEqual((on_stick["name"], on_stick["erase_without_asking"], "disk" in on_stick), ("first", False, False))
        self.assertFalse(os.path.exists(f"{self.root}/agos/secrets.json"))
        self.assertNotIn("tskey-test", "\n".join(run.log))
        run.keep(True, True)
        self.assertEqual(json.loads(pathlib.Path(self.root, "agos/secrets.json").read_text()), {"tailscale_key": "tskey-test"})
        self.assertTrue(json.loads(pathlib.Path(self.root, "agos/answers.json").read_text())["erase_without_asking"])

    def test_the_next_machine_needs_nobody(self):
        run = self.flow(NVME, answers={"name": "agos-1"}, machines=["agos-1", "agos-2"])
        self.wait(run, "done")
        # agos-3 is a name that the network knows.
        self.assertEqual(self.machine.installed[0][0]["name"], "agos-4")
        self.assertEqual([m["name"] for m in run.machines], ["agos-1", "agos-2", "agos-4"])
        # The next one starts again from the first name, so that a free one is found.
        self.assertEqual(json.loads(pathlib.Path(self.root, "agos/answers.json").read_text())["name"], "agos-1")

    def test_data_needs_one_key(self):
        run = self.flow(WINDOWS, answers={}, machines=["agos-1"])
        self.wait(run, "ask")
        time.sleep(0.3)
        self.assertEqual(self.machine.installed, [])
        run.begin({"disk": "/dev/sda"})
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "agos-2")

    def test_data_goes_when_the_owner_said_so(self):
        run = self.flow(WINDOWS, answers={"erase_without_asking": True})
        self.wait(run, "done")

    def test_stop_and_change(self):
        run = self.flow(WINDOWS, answers={"erase_without_asking": True, "name": "x"})
        self.wait(run, "countdown")
        run.stop()
        time.sleep(1)
        self.assertEqual((run.screen, self.machine.installed), ("ask", []))
        run.change()
        self.assertEqual((run.state()["screen"], run.state()["chosen"]), ("form", ["ssh"]))

    def test_a_machine_that_has_agos(self):
        run = self.flow(AGOS, answers={"erase_without_asking": True})
        self.wait(run, "agos")
        time.sleep(0.3)
        self.assertEqual(self.machine.installed, [])
        # Only when the stick is gone.
        self.assertIsNone(self.machine.restarts[0][0])
        run.again()
        self.assertTrue(self.machine.restarts[0][1]())
        run.begin({"disk": "/dev/sda"})
        self.wait(run, "done")

    def test_another_disk_with_agos(self):
        run = self.flow(AGOS, NVME, answers={})
        self.wait(run, "agos")
        run.again()
        with self.assertRaises(saved.Bad) as error:
            run.begin({"disk": "/dev/nvme0n1"})
        self.assertIn("has agOS too", str(error.exception))
        self.assertEqual((run.screen, self.machine.installed), ("ask", []))
        run.begin({"disk": "/dev/sda"})
        self.wait(run, "done")

    def test_a_machine_that_is_installed_again_keeps_its_name(self):
        run = self.flow({**AGOS, "serial": "S7"}, answers={"name": "agos-1"})
        self.wait(run, "agos")
        run.machines = [{"name": "agos-1"}, {"name": "agos-2", "serial": "S7"}]
        run.again()
        self.assertEqual(run.state()["disks"][0]["name"], "agos-2")
        run.begin({"disk": "/dev/sda"})
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "agos-2")

    def test_broken_answers_give_the_form(self):
        (pathlib.Path(self.root) / "agos").mkdir()
        (pathlib.Path(self.root) / "agos/answers.json").write_text('{"version": 1, "na')
        run = self.flow(NVME)
        self.assertIn("half written", self.wait(run, "form")["problem"])

    def test_no_disk(self):
        run = self.flow(answers={})
        self.wait(run, "no-disk")
        self.machine.found = [NVME]
        run.look_again()
        self.wait(run, "done")

    def test_wifi_from_the_stick(self):
        run = self.flow(NVME, answers={}, secrets={"wifi": {"ssid": "home", "password": "wifi-password"}}, online=False)
        run.wait_for_network = lambda seconds, real=run.wait_for_network: real(min(seconds, 2))
        self.wait(run, "done")
        self.assertEqual(self.machine.wifi, [("home", "wifi-password")])
        self.assertNotIn("wifi-password", "\n".join(run.log))

    def test_asks_only_for_the_wifi(self):
        run = self.flow(NVME, answers={}, online=False)
        run.wait_for_network = lambda seconds, real=run.wait_for_network: real(min(seconds, 2))
        self.wait(run, "network")
        run.join_wifi("home", "wifi-password")
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][1]["wifi"]["ssid"], "home")

    def test_a_failure_says_why_and_can_be_repeated(self):
        run = self.flow(WINDOWS)
        self.wait(run, "form")
        self.machine.breaks = "the disk is broken: tskey-test"
        given = {"name": "a", "disk": "/dev/sda", "timezone": "UTC", "bundle": [], "ssh_keys": [], "tailscale_key": "tskey-test"}
        run.begin(given)
        shown = self.wait(run, "failed")
        self.assertEqual(shown["error"], {"text": "the disk is broken: ***", "saved": True})
        log = pathlib.Path(self.root, "agos/install.log").read_text()
        self.assertIn("the key is ***", log)
        self.assertNotIn("tskey-test", log)
        self.machine.breaks = None
        run.begin({"disk": "/dev/sda"})
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "a")

    def test_refuses_two_installs_and_a_disk_that_is_gone(self):
        run = self.flow(WINDOWS)
        self.wait(run, "form")
        with self.assertRaises(saved.Bad):
            run.begin({"disk": "/dev/sdz", "bundle": []})
        # The stick itself, by its name.
        with self.assertRaises(saved.Bad):
            run.begin({"disk": "/dev/sdb", "bundle": []})
        run.screen = "working"
        with self.assertRaises(saved.Bad):
            run.begin({"disk": "/dev/sda", "bundle": []})


if __name__ == "__main__":
    unittest.main()
