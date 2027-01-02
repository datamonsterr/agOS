"""Tests of the rules and the flow, without a disk and without a network: python3 -m unittest."""

import base64
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request

import disks
import flow
import install
import net
import saved
import sizes

spec = importlib.util.spec_from_file_location("page", pathlib.Path(__file__).with_name("__main__.py"))
page = importlib.util.module_from_spec(spec)
spec.loader.exec_module(page)

GB = disks.GB
BUNDLE = [{"title": "Access", "items": [{"id": "ssh", "title": "SSH", "packages": []}, {"id": "claude-code", "title": "Claude Code", "packages": ["claude-code"]}]}]
PRESETS = {"start": [], "languages": {"rust": ["c"], "c": []}}
KEY = "ssh-ed25519 " + base64.b64encode(b"\0\0\0\x0bssh-ed25519\0\0\0\x20" + b"k" * 32).decode()


def folder(test):
    """An empty one, which goes when the test ends."""
    made = tempfile.mkdtemp()
    test.addCleanup(shutil.rmtree, made, ignore_errors=True)
    return made


def disk(name, size=500 * GB, parts=(), **more):
    children = [{"name": f"{name}{i}", "path": f"/dev/{name}{i}", "type": "part", "size": GB, "partuuid": f"{name}-{i}", **p} for i, p in enumerate(parts, 1)]
    return {"name": name, "path": f"/dev/{name}", "type": "disk", "size": size, "rm": False, "ro": False, "children": children, **more}


MIB = 1 << 20
BOOT = {"label": "AGOS-BOOT", "fstype": "vfat", "partlabel": "agos-boot", "size": 1024 * MIB}
NEW = {"label": "agos-root", "fstype": "xfs", "partlabel": "agos-new", "size": 500 * GB - 1026 * MIB}


def cut_off(name, *more, **changes):
    """What an install leaves that lost its power."""
    return disk(name, parts=[BOOT, {**NEW, **changes}, *more], tran="sata", pttype="gpt", model="Old")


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

    def test_says_why_a_disk_is_no_choice(self):
        def why(*found):
            return [d["refused"] for d in disks.internal(found)]

        self.assertEqual(why(STICK, NVME, WINDOWS), [None, None])
        self.assertEqual(why(disk("sdc", 8 * GB), disk("sdd", parts=[{"mountpoints": ["/mnt"]}])), ["Too small, agOS needs 20 GB", "In use: /dev/sdd1 is in use at /mnt"])
        old = {**AGOS, "model": "Old"}
        self.assertEqual(why(old, NVME), [None, "Old has agOS, and this computer could start from the wrong disk"])
        self.assertEqual(why(cut_off("sda"), NVME)[1], "Old has agOS, and this computer could start from the wrong disk")
        locked = disk("sde", ro=True, model="Locked")
        self.assertEqual([(d["model"], d["refused"]) for d in disks.no_choice([STICK, NVME, locked])["disks"]], [("Locked", "Read-only")])

    def test_says_when_there_are_usb_disks(self):
        self.assertFalse(disks.no_choice([STICK, NVME, disk("loop1"), disk("sr0", type="rom", rm=True)])["removable"])
        for other in (disk("sdc", tran="usb"), disk("mmcblk0", tran="mmc", card="SD")):
            self.assertTrue(disks.no_choice([STICK, NVME, other])["removable"])
            self.assertEqual(disks.no_choice([STICK, NVME, other])["disks"], [])

    def test_describes_a_disk_for_its_owner(self):
        kinds = [(NVME, "NVMe"), (disk("sda", tran="sata", rota=False), "SSD"), (disk("sda", tran="sata", rota=True), "Hard disk"),
                 (disk("vda", tran="virtio", rota=True), ""), (disk("mmcblk1", tran="mmc", card="MMC", rota=False), "eMMC")]  # fmt: skip
        for one, name in kinds:
            self.assertEqual(disks.describe(one)["kind"], name)
        parts = [{"fstype": "vfat", "size": 104857600, "label": "SYSTEM"}, {"parttypename": "Microsoft reserved"}, {"fstype": "ntfs", "size": 255 * GB}, {}]
        self.assertEqual([tuple(p.values()) for p in disks.describe(disk("sda", parts=parts))["partitions"]], [
            ("sda1", "105 MB", "FAT", "SYSTEM"), ("sda2", "1 GB", "Microsoft reserved", ""), ("sda3", "255 GB", "NTFS", ""), ("sda4", "1 GB", "unknown", "")])  # fmt: skip
        self.assertEqual([p["holds"] for p in disks.describe(disk("sda", fstype="ext4"))["partitions"]], ["ext4"])
        self.assertEqual(disks.describe(NVME)["partitions"], [])

    def test_says_what_is_on_it(self):
        self.assertIsNone(disks.content(NVME))
        self.assertEqual(disks.content(WINDOWS), "Windows, 3 partitions")
        self.assertEqual(disks.content(AGOS), "agOS")
        self.assertEqual(disks.content(disk("sda", fstype="isw_raid_member")), "a part of a RAID")
        self.assertEqual(disks.content(disk("sda", parts=[{"fstype": "vfat"}, {"fstype": "crypto_LUKS"}])), "encrypted data, 2 partitions")
        self.assertEqual(disks.content(disk("sda", parts=[{"fstype": "exfat"}])), "files (exfat), 1 partition")
        self.assertEqual(disks.content(disk("sda", parts=[{}])), "partitions that no program here knows, 1 partition")
        self.assertEqual(disks.content(disk("sda", written=True)), "data that no program here knows")

    def test_only_our_own_half_finished_install_is_empty(self):
        self.assertIsNone(disks.content(cut_off("sda")))
        self.assertIsNone(disks.content(cut_off("sda", fstype=None, label=None)))
        bios = [{"partlabel": "agos-grub", "size": MIB}, {**BOOT, "label": "agos-boot", "fstype": "ext4"}, {**NEW, "size": NEW["size"] - MIB}]
        self.assertIsNone(disks.content(disk("sda", parts=bios, pttype="gpt")))
        for other in (
            cut_off("sda", {"fstype": "ext4", "label": "photos"}),
            cut_off("sda", size=300 * GB),  # the rest of the disk can have a partition that was deleted
            cut_off("sda", fstype="ext4"),
            cut_off("sda", label="photos"),
            cut_off("sda", children=[{"name": "md0", "path": "/dev/md0", "type": "raid1", "size": GB}]),
            disk("sda", parts=[{"partlabel": "agos-new", "fstype": "ext4"}], pttype="gpt"),
            {**cut_off("sda"), "pttype": "dos"},
        ):
            self.assertIsNotNone(disks.content(other), other)
            self.assertNotEqual(self.plan(STICK, other)["do"], "start")

    def test_an_empty_disk_has_only_zeros(self):
        size = 24 << 30

        def look(*writes, table=None):
            with tempfile.NamedTemporaryFile() as file:
                file.truncate(size)
                for at, data in writes:
                    os.pwrite(file.fileno(), data, at)
                return disks.is_written(file.name, size, table)

        self.assertFalse(look())
        # A new and empty list of partitions.
        table = (512, b"EFI PART"), (size - 512, b"EFI PART")
        self.assertFalse(look(*table, table="gpt"))
        self.assertTrue(look(*table))
        self.assertTrue(look(*table, (1 << 20, b"x"), table="gpt"))
        for at in (0, 2 * MIB + 7, size - 2 * MIB, size - 1):
            self.assertTrue(look((at, b"x")), at)
        # One file of 256 MB, wherever it is.
        for at in (300 * MIB, size // 2, size - 400 * MIB):
            self.assertTrue(look((at, os.urandom(256 * MIB))), at)
        self.assertTrue(disks.is_written("/no/such/disk", 1 << 30))
        with tempfile.NamedTemporaryFile() as file:
            file.truncate(1 << 30)
            self.assertTrue(disks.is_written(file.name, 2 << 30), "it cannot be read to its end")

    def test_two_sticks(self):
        self.assertEqual(disks.sticks([STICK, NVME]), ["sdb"])
        self.assertEqual(disks.sticks([STICK, {**STICK, "name": "sdc"}]), ["sdb", "sdc"])

    def test_lsblk_shows_partitions_inside_their_disk(self):
        """Without NAME, it can print a list with no children."""
        out = subprocess.run(["lsblk", "--json", "--output", disks.COLUMNS], capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)
        for command in re.findall(r'"--output", "([^"]*)"', pathlib.Path(install.__file__).read_text()):
            self.assertIn("NAME", command.split(","))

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
        self.root = folder(self)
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
        self.assertEqual(self.load()["answers"], {**self.answers, "auto_update": True, "erase_without_asking": False})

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
            ('{"version": 1, "bundle": [], "name": "vm"}', "the test machine"),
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

    def test_no_old_copy_of_a_secret(self):
        """A file that is replaced stays on the stick until something else is written there."""
        self.stick.save(self.answers, {"tailscale_key": "tskey-one"})
        with open(f"{self.folder}/secrets.json", "rb") as before:
            place = os.fstat(before.fileno()).st_ino
            self.stick.save({**self.answers, "erase_without_asking": True}, {"tailscale_key": "tskey-one"})
            self.assertEqual(os.stat(f"{self.folder}/secrets.json").st_ino, place, "it was written again for nothing")
            self.stick.save(self.answers, {"tailscale_key": "tskey-two"})
            self.assertEqual(before.read().strip(), b"")
        with open(f"{self.folder}/secrets.json", "rb") as before:
            self.stick.save(self.answers, None)
            self.assertEqual(before.read().strip(), b"")

    def test_names(self):
        self.stick.installed({"name": "agos-1"})
        self.stick.installed({"name": "agos-2"})
        self.stick.installed({"name": "agos-2", "installed": "again"})
        self.assertEqual([m["name"] for m in self.load()["machines"]], ["agos-1", "agos-2"])
        self.assertEqual(saved.next_name("agos-1", {"agos-1", "agos-2"}), "agos-3")
        self.assertEqual(saved.next_name("agos-1", set()), "agos-1")
        self.assertEqual(saved.next_name("box", {"box"}), "box-1")
        self.assertEqual(saved.next_name("7", {"7"}), "agos-1")
        # Not a name before it: the machines before this one can be on another stick.
        self.assertEqual(saved.next_name("lab-7", {"lab-7"}), "lab-8")
        saved.check_name(saved.next_name("9" * 63, {"9" * 63}))
        saved.check_name(saved.next_name("a" + "9" * 62, {"a" + "9" * 62}))
        saved.check_name(saved.next_name("a" * 63, {"a" * 63}))

    def test_keys_on_the_stick(self):
        os.makedirs(self.folder)
        pathlib.Path(f"{self.root}/id.pub").write_text(KEY + " me@laptop\nnot a key\n")
        pathlib.Path(f"{self.root}/._id.pub").write_text(KEY)
        self.assertEqual(self.load()["keys"], [{"file": "id.pub", "key": KEY + " me@laptop"}])


class Net(unittest.TestCase):
    def test_its_own_name_is_not_in_use(self):
        """The router still knows the name that this machine had, with the address that it has now."""
        known = {"lab-1": "192.0.2.2", "lab-2.lan": "192.0.2.9"}

        def ask(name, _):
            if name not in known:
                raise OSError("no such name")
            return [(None, None, None, "", (known[name], 0))]

        self.addCleanup(setattr, net.socket, "getaddrinfo", net.socket.getaddrinfo)
        self.addCleanup(setattr, net, "own_addresses", getattr(net, "own_addresses", None))
        net.socket.getaddrinfo, net.own_addresses = ask, lambda: {"192.0.2.2"}
        self.assertEqual(net.names_in_use(["lab-1", "lab-2", "lab-3"]), {"lab-2"})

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

    def test_addresses(self):
        # As "ip -json address show scope global up" answers on the stick.
        links = [{}, {"ifname": "eth0", "addr_info": [{"family": "inet", "local": "192.0.2.15"}, {}]}, {"ifname": "eth1", "addr_info": [{}]}]
        self.assertEqual(net.addresses_in(links), ["192.0.2.15"])

    def test_key(self):
        shown = net.show_key(KEY + " me@laptop")
        self.assertEqual((shown["type"], shown["comment"]), ("ssh-ed25519", "me@laptop"))
        self.assertRegex(shown["fingerprint"], r"^SHA256:[A-Za-z0-9+/]{43}$")
        whole = base64.b64decode(KEY.split()[1])
        for bad in ("ssh-rsa " + KEY.split()[1], "ssh-ed25519 " + base64.b64encode(whole[:-3]).decode() + " me@a-long-name-of-a-laptop"):
            with self.assertRaises(saved.Bad):
                net.show_key(bad)
            with self.assertRaises(saved.Bad):
                saved.check({"version": 1, "bundle": ["ssh"], "ssh_keys": [bad]}, {"ssh"})

    def test_an_answer_without_a_date(self):
        class Answer(io.BytesIO):
            headers = {"Date": None}

        self.addCleanup(setattr, urllib.request, "urlopen", urllib.request.urlopen)
        urllib.request.urlopen = lambda *a, **k: Answer(b"StoreDir: /nix/store")
        with self.assertRaises(net.NoNetwork):
            net.probe()

    def test_zone(self):
        table = "# comment\nVN\t+1045+10640\tAsia/Ho_Chi_Minh\nUS\t+404251-0740023\tAmerica/New_York\tEastern\n"
        self.assertEqual(net.first_zone(table, "VN"), "Asia/Ho_Chi_Minh")
        self.assertIsNone(net.first_zone(table, "XX"))


class Sizes(unittest.TestCase):
    def test_reads_the_index_and_the_cache(self):
        self.assertEqual(sizes.paths_of(["a\t/s/1 /s/2\tprog\n", "b\t/s/3\t\n"], {"a"}), {"a": ["/s/1", "/s/2"]})
        self.assertEqual(sizes.read_narinfo("StorePath: x\nFileSize: 12\nReferences: a b\n"), (12, ["a", "b"]))

    def test_knows_what_the_servers_download(self):
        found = sizes.servers(pathlib.Path("../../nix/server.sh").read_text())
        items = [i for g in json.loads(pathlib.Path("../bundle.json").read_text()) for i in g["items"]]
        self.assertEqual(sorted(found), sorted(i["service"] for i in items if "first_start_mb" in i and i["service"] != "maker_agents"))
        self.assertEqual([len(urls) for _, urls in sorted(found.items())], [2, 1, 1])
        for url in sum(found.values(), []):
            self.assertRegex(url, r"^https://github\.com/[^$]+/download/[^$]+/[^$/]+$")
        downloads = {
            **json.loads(pathlib.Path("../../nix/downloads.json").read_text()),
            **json.loads(pathlib.Path("../../nix/maker-agents.json").read_text()),
        }
        self.assertLessEqual({"claude-code", "agy", "github-copilot-cli"}, set(downloads))
        for entry in downloads.values():
            self.assertRegex(entry["url"], r"^https://")
            self.assertRegex(entry["hash"], r"^sha256-[A-Za-z0-9+/=]+$")

    def base(self, url, server=""):
        """A base system with one package from its maker, and one server."""
        root = pathlib.Path(folder(self))
        (root / "agos/downloads").mkdir(parents=True)
        (root / "etc/agos").mkdir(parents=True)
        name = f"{1:032}-claude"
        (root / "agos/packages").write_text(f"claude\t/nix/store/{name}\tclaude\n")
        (root / f"agos/downloads/{name}").write_text(f'Derive([("url","{url}/claude")])')
        (root / "etc/agos/server").write_text(f"  goat2)\n    url={url}\n    file=goat.tar.gz mb=1\n    ;;\n")
        return str(root)

    def test_a_download_that_its_maker_has_removed(self):
        gone = set()

        class Maker(page.http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_HEAD(self):
                self.send_response(404 if self.path in gone else 200)
                self.send_header("Content-Length", "7")
                self.end_headers()

        root = self.base(self.serve(Maker))
        bundle = [{"items": [{"id": "claude-code", "title": "Claude Code", "packages": ["claude"], "service": None}, {"id": "goat2", "title": "GOAT 2", "packages": [], "service": "goat2"}]}]

        def counted():
            now = sizes.Sizes(bundle, root)
            end = time.monotonic() + 4
            while not now.ready:
                self.assertLess(time.monotonic(), end, "it counts for ever")
                time.sleep(0.01)
            return now

        now = counted()
        self.assertEqual((now.known()["gone"], sum(now.sizes.values())), ({}, 7))
        now.check(["claude-code", "goat2"])
        # It was there when the page counted, and is not there right before the disk is erased.
        for path, one, title in (("/claude", "claude-code", "Claude Code"), ("/goat.tar.gz", "goat2", "GOAT 2")):
            gone.clear()
            gone.add(path)
            with self.assertRaisesRegex(saved.Bad, f"{title} cannot be downloaded: .+404.+ Nothing was erased"):
                now.check(["claude-code", "goat2"])
            self.assertEqual(list(counted().known()["gone"]), [one])
        now.check(["claude-code"])

    def serve(self, handler):
        server = page.http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}"

    def test_a_network_that_loses_answers(self):
        root = pathlib.Path(self.base("http://127.0.0.1:1"))
        names = [f"{n:032}-part{n}" for n in range(30)]
        (root / "agos/packages").write_text(f"big\t/nix/store/{names[0]}\tbig\n")
        asked = []

        class Cache(page.http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def do_GET(self):
                number = int(self.path[1:33])
                asked.append(number)
                # Each third part gets no answer at first.
                if number % 3 == 0 and asked.count(number) == 1:
                    self.close_connection = True
                    return
                more = " ".join(names[1:]) if number == 0 else ""
                text = f"FileSize: 10\nReferences: {more}\n".encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(text)))
                self.end_headers()
                self.wfile.write(text)

        self.addCleanup(setattr, sizes, "CACHE", sizes.CACHE)
        sizes.CACHE = self.serve(Cache)
        counted = sizes.Sizes([{"title": "a", "items": [{"id": "big", "packages": ["big"]}]}], str(root))
        end = time.monotonic() + 4
        while not counted.ready:
            self.assertLess(time.monotonic(), end, "it waits, or starts from zero")
            time.sleep(0.01)
        self.assertEqual((sorted(counted.needs["big"]), sum(counted.sizes.values())), (names, 300))
        self.assertEqual(len(asked), 40)


class Computer:
    """A machine for the tests of the flow. It remembers what was erased."""

    firmware = "uefi"
    expected = (install.Failed, net.NoNetwork)
    other_disks = install.Changed

    def __init__(self, root, *found):
        self.stick = saved.Stick(lambda writable: same(root))
        self.found, self.online, self.breaks = list(found), True, None
        self.installed, self.wifi, self.restarts, self.before_erase = [], [], [], lambda: None
        self.sticks = [STICK]
        self.blind, self.looks = None, 0

    memory = staticmethod(lambda: 8 << 30)
    addresses = staticmethod(lambda: ["192.0.2.2"])
    zone = staticmethod(lambda: "Asia/Ho_Chi_Minh")
    correct_clock = staticmethod(lambda right: False)
    probe = staticmethod(time.time)

    def scan(self, say=None):
        self.looks += 1
        if self.blind:
            raise OSError(self.blind)
        found = [*self.sticks, *self.found]
        return disks.internal(found), False, disks.sticks(found), disks.no_choice(found)

    def has_address(self):
        return self.online

    def names_in_use(self, names):
        return {"agos-3"} & set(names)

    def connect(self, ssid, password):
        self.wifi.append((ssid, password))
        self.online = True

    def install(self, answers, secrets, shown, step, progress, log, seen):
        step("Erase the disk")
        self.before_erase()
        real, disks.scan = disks.scan, lambda: [*self.sticks, *self.found]
        try:
            install.look_once_more(shown, seen)
        finally:
            disks.scan = real
        log("the key is tskey-test and the word is wifi-password")
        if self.breaks:
            raise install.Failed(self.breaks)
        self.installed.append((answers, secrets))
        return True

    def restart(self, left, stopped, names=None):
        self.restarts.append((left(), stopped))


class Install(unittest.TestCase):
    def setUp(self):
        self.addCleanup(setattr, disks, "scan", disks.scan)
        self.shown = disks.describe(disk("sda", model="A", serial="S1"))

    def look(self, *found):
        disks.scan = lambda: [STICK, *found]
        return install.look_once_more(self.shown)["path"]

    def test_looks_at_the_disk_once_more(self):
        self.assertEqual(self.look(disk("sda", model="A", serial="S1")), "/dev/sda")
        for now in (
            [],
            [disk("sda", model="A", serial="S2")],
            [disk("sda", 400 * GB, model="A", serial="S1")],
            [disk("sda", model="A", serial="S1", tran="usb")],
            [disk("sda", model="A", serial="S1", seq="9")],
            [disk("sda", model="A", serial="S1", parts=[{"fstype": "ext4"}])],
            [{**STICK, "name": "sda", "path": "/dev/sda", "serial": "S1", "model": "A"}],
        ):
            with self.assertRaises(install.Failed):
                self.look(*now)

    def erased(self, *others, chosen=None):
        """What prepare() clears before it stops at the new partitions."""
        done = []

        def run(*command, text=None):
            if command[0] == "sfdisk":
                raise install.Failed("the end of this test")
            done.append(command)
            return ""

        self.addCleanup(setattr, install, "run", install.run)
        self.addCleanup(setattr, install, "unmount", install.unmount)
        install.run, install.unmount = run, lambda: None
        chosen = chosen or disk("sda", model="A", serial="S1")
        self.shown = disks.describe(chosen)
        disks.scan = lambda: [STICK, chosen, *others]
        with self.assertRaises(install.Failed) as error:
            install.prepare(self.shown, "uefi", lambda name: None)
        return [c[-1] for c in done if c[0] == "wipefs"], str(error.exception)

    def test_two_disks_with_the_labels_of_agos(self):
        """The system finds its partitions by label, so it could start from the other disk."""
        finished = [BOOT, {**NEW, "partlabel": "agos-root"}]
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
        # An install that was cut off has the labels too. Nothing but the chosen disk is ever written.
        for other in (cut_off("sdc", model="Old"), cut_off("sdc", {"fstype": "ext4"}, model="Old")):
            erased, says = self.erased(other)
            self.assertEqual(erased, [])
            self.assertRegex(says, "Old, .+ Take that disk out, or install on it")

    def test_looks_for_the_downloads_and_the_wifi_before_it_erases(self):
        for name, value in (("run", lambda *command, text=None: ""), ("prepare", lambda *_: self.fail("the disk was erased"))):
            self.addCleanup(setattr, install, name, getattr(install, name))
            setattr(install, name, value)

        def gone(ids):
            raise saved.Bad(f"{ids} is gone")

        for secrets, check, says in (({}, gone, "claude-code.. is gone"), ({"wifi": {"ssid": "x", "password": "short"}}, lambda ids: None, "8 to 63")):
            with self.assertRaisesRegex(saved.Bad, says):
                install.install({"bundle": ["claude-code"]}, secrets, self.shown, lambda name: None, None, lambda line: None, None, check)

    def test_corrupt_root_image_refuses_before_erase(self):
        """A failed boot integrity check stops before wipefs touches the disk."""
        root_img = pathlib.Path(folder(self), "agos-root.sfs")
        root_img.write_bytes(b"corrupt")
        self.addCleanup(setattr, install, "ROOT_IMAGE", install.ROOT_IMAGE)
        install.ROOT_IMAGE = str(root_img)
        real_sub = install.subprocess.run
        self.addCleanup(setattr, install.subprocess, "run", real_sub)
        install.subprocess.run = lambda *a, **kw: subprocess.CompletedProcess(a[0], 0, "exit-code\n", "") if "agos-root-image-verify.service" in a[0] else real_sub(*a, **kw)
        erased, says = self.erased()
        self.assertEqual(erased, [])
        self.assertIn("failed integrity verification", says)

    def test_erases_only_its_own_partitions(self):
        self.assertEqual(self.erased(chosen=disk("sda", parts=[{}, {}]))[0], ["/dev/sda1", "/dev/sda2", "/dev/sda"])
        array = {"name": "md0", "path": "/dev/md0", "type": "raid1", "size": GB}
        for chosen in (
            disk("sda", parts=[{"fstype": "linux_raid_member", "children": [array]}]),
            {**disk("sda", fstype="linux_raid_member"), "children": [array]},
            disk("sda", parts=[{"fstype": "ext4", "mountpoints": ["/home"]}]),
            disk("sda", parts=[{"fstype": "swap", "mountpoints": [None, "[SWAP]"]}]),
        ):
            erased, says = self.erased(chosen=chosen)
            self.assertEqual(erased, [])
            self.assertRegex(says, "uses /dev/sda|in use at")

    def test_removes_only_the_start_entry_of_this_disk(self):
        done = []
        entry = "Boot{}* {}\tHD(1,GPT,{},0x800,0x200000)/\\EFI\\BOOT\\BOOTX64.EFI\n      dp: 04 01\n"
        listed = "BootOrder: 0007,0001,0002,0003\n" + "".join(entry.format(*e) for e in (("0001", "agOS", "aaaa-1"), ("0002", "agOS", "cccc-1"), ("0003", "Linux", "aaaa-1"), ("0007", "agOS", "ffff-1")))

        def run(*command, text=None):
            done.append(command)
            return listed

        self.addCleanup(setattr, install, "run", install.run)
        install.run = run
        install.boot_from_disk_next("/dev/sda", ["aaaa-1", "aaaa-2"])
        self.assertEqual([c[c.index("--bootnum") + 1] for c in done if "--delete-bootnum" in c], ["0001"])
        self.assertEqual(done[-1][-2:], ("--bootnext", "0007"))

    def test_the_tailscale_key_only_for_tailscale(self):
        self.addCleanup(setattr, install, "ROOT", install.ROOT)
        for bundle, wanted in (["ssh"], False), (["ssh", "tailscale"], True):
            install.ROOT = folder(self)
            install.write_secrets({"tailscale_key": "tskey-test"}, bundle)
            key = pathlib.Path(install.ROOT, "var/lib/tailscale/authkey")
            self.assertEqual(key.exists(), wanted)
        self.assertEqual((key.read_text(), key.stat().st_mode & 0o777), ("tskey-test\n", 0o600))

    def test_a_wrong_configuration_erases_nothing(self):
        """Neither one that config.py refuses, nor one that only the base system can refuse."""
        for name, value in (("run", None), ("prepare", lambda *_: self.fail("the disk was erased"))):
            self.addCleanup(setattr, install, name, getattr(install, name))
            setattr(install, name, value)
        for program in ("config.py", "agos-install-system --check"):

            def run(*command, text=None, _program=program):
                if _program in " ".join(command):
                    raise install.Failed("Europe/Berlinn is not a time zone")
                return ""

            install.run = run
            with self.assertRaises(install.Failed) as error:
                install.install({"bundle": []}, {}, self.shown, lambda name: None, None, lambda line: None)
            self.assertIn("Berlinn", str(error.exception))


class Flow(unittest.TestCase):
    def setUp(self):
        self.root = folder(self)
        # The seconds of a countdown pass faster.
        real = disks.plan
        self.addCleanup(setattr, disks, "plan", real)
        disks.plan = lambda *a: {**(p := real(*a)), **({"seconds": p["seconds"] / 50} if "seconds" in p else {})}

    def flow(self, *found, answers=None, secrets=None, machines=(), online=True, half=None, history=None):
        folder = pathlib.Path(self.root) / "agos"
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir()
        if answers is not None:
            (folder / "answers.json").write_text(json.dumps({"version": 1, "ssh_keys": [KEY], "bundle": ["ssh"], **answers}))
        if half:
            (folder / "answers.json").write_text(half)
        if secrets:
            (folder / "secrets.json").write_text(json.dumps(secrets))
        (folder / "machines.json").write_text(history or json.dumps({"machines": [{"name": n} for n in machines]}))
        self.machine = Computer(self.root, *found)
        self.machine.online = online
        run = flow.Flow(self.machine, BUNDLE, PRESETS)
        threading.Thread(target=run.start, daemon=True).start()
        return run

    def begin(self, run, given):
        """As the page does: with the disks that it shows."""
        run.begin(given, [d["mark"] for d in run.state()["disks"]])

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
            self.begin(run, {"disk": "/dev/sda", "bundle": ["ssh"], "ssh_keys": []})
        self.assertEqual(self.machine.installed, [])
        self.begin(run, {"name": "first", "disk": "/dev/sda", "timezone": "UTC", "bundle": ["ssh"], "ssh_keys": [KEY], "tailscale_key": "tskey-test"})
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
        self.begin(run, {"disk": "/dev/sda"})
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
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "done")

    def test_another_disk_comes_while_it_counts(self):
        """Yes was only said to the disks that were there, or by the rules for them."""
        other = disk("sdc", tran="sata", model="Late")
        for change in (lambda m: m.found.append(other), lambda m: m.found.__setitem__(0, WINDOWS | {"name": NVME["name"], "path": NVME["path"]}), lambda m: m.found.append(AGOS)):
            run = self.flow(NVME, answers={})
            came = threading.Event()
            self.machine.before_erase = lambda c=change, m=self.machine, e=came: None if e.is_set() else (c(m), e.set())
            self.assertTrue(came.wait(10))
            time.sleep(0.5)
            self.assertIn(run.screen, ("ask", "agos"))
            self.assertEqual(self.machine.installed, [])

    def test_another_disk_comes_while_it_waits_for_the_network(self):
        run = self.flow(NVME, answers={}, online=False)
        shown, show = [], run.show
        run.show = lambda screen, **values: (shown.append(screen), show(screen, **values))
        time.sleep(0.5)
        self.machine.found.append(WINDOWS)
        self.machine.online = True
        self.wait(run, "ask")
        self.assertEqual((shown, len(run.state()["disks"]), self.machine.installed), (["ask"], 2, []))

    def test_yes_is_only_for_the_disks_on_the_page(self):
        for first, change in ((WINDOWS, {"serial": "S9"}), (WINDOWS, {"seq": "9"}), (NVME, {"children": [{"name": "n1", "type": "part", "size": GB, "fstype": "ext4"}]})):
            run = self.flow(first)
            self.wait(run, "form")
            self.machine.found[0] = first | change
            self.begin(run, {"disk": first["path"], "bundle": ["ssh"], "ssh_keys": [KEY]})
            shown = self.wait(run, "ask")
            self.assertIn("have changed", shown["notice"])
            self.assertEqual(self.machine.installed, [])
            # The page now shows the new one, and a person can say yes to it.
            self.begin(run, {"disk": first["path"]})
            self.wait(run, "done")
        run = self.flow(WINDOWS, answers={})
        self.wait(run, "ask")
        run.begin({"disk": "/dev/sda"}, ["what an old page has shown"])
        self.assertEqual((run.screen, bool(run.notice), self.machine.installed), ("ask", True, []))

    def test_try_again_is_only_for_the_same_disk(self):
        for change, wanted in ((lambda d: cut_off("sda") | {"tran": "sata"}, "done"), (lambda d: d | {"seq": "9"}, "ask")):
            old = disk("sda", tran="sata", model="Old")
            run = self.flow(old)
            self.wait(run, "form")
            self.machine.breaks = "a cable is loose"
            self.begin(run, {"disk": "/dev/sda", "bundle": ["ssh"], "ssh_keys": [KEY]})
            self.wait(run, "failed")
            self.machine.breaks, self.machine.found[0] = None, change(old)
            self.begin(run, {"disk": "/dev/sda"})
            self.wait(run, wanted)
            self.assertEqual(len(self.machine.installed), wanted == "done")

    def test_change_turns_erasing_off_and_the_page_shows_what_is_saved(self):
        run = self.flow(WINDOWS, answers={"erase_without_asking": True}, secrets={"tailscale_key": "tskey-test"})
        self.wait(run, "countdown")
        run.change()
        self.begin(run, {"disk": "/dev/sda", "bundle": ["ssh"], "ssh_keys": [KEY]})
        shown = self.wait(run, "done")["kept"]
        on_stick = json.loads(pathlib.Path(self.root, "agos/answers.json").read_text())
        self.assertEqual((on_stick["erase_without_asking"], shown["erase"]), (False, False))
        self.assertEqual((shown["secrets"], shown["ever"]), (False, True))
        run.keep(False, True)
        self.assertTrue(run.state()["kept"]["erase"])

        def broken(*_):
            raise OSError("it is gone")

        run.machine.stick.save = broken
        run.keep(False, False)
        self.assertEqual((run.state()["kept"]["erase"], run.state()["kept"]["error"]), (True, "it is gone"))

    def test_another_disk_with_half_an_install(self):
        """Nothing but the chosen disk is ever written, so a person must take it out, or choose it."""
        run = self.flow(WINDOWS, cut_off("sdc", model="Old"), answers={})
        shown = self.wait(run, "ask")
        with self.assertRaisesRegex(saved.Bad, "Old, .+ Take that disk out, or install on it"):
            self.begin(run, {"disk": "/dev/sda"})
        self.assertEqual(self.machine.installed, [])
        self.assertEqual(len(shown["disks"]), 2)
        self.begin(run, {"disk": "/dev/sdc"})
        self.wait(run, "done")

    def test_try_again_keeps_the_name(self):
        run = self.flow(WINDOWS, answers={"name": "lab-1"}, machines=["lab-1"])
        self.wait(run, "ask")
        self.machine.breaks = "no space"
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "failed")
        self.machine.breaks = None
        # Now the network has the name that this machine got, from the failed try.
        run.taken = {"lab-2"}
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "lab-2")

    def test_try_again_after_an_install_without_a_person(self):
        run = None
        real = Computer.__init__
        self.addCleanup(setattr, Computer, "__init__", real)
        Computer.__init__ = lambda computer, *args: (real(computer, *args), setattr(computer, "breaks", "no space"))[0]
        run = self.flow(NVME, answers={"name": "lab-1"}, machines=["lab-1"])
        self.wait(run, "failed")
        self.machine.breaks = None
        run.begin({"disk": run.state()["disk"]["path"]}, None)
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "lab-2")

    def test_a_damaged_list_of_machines(self):
        for damaged in ('{"machines": [{"name": "lab-1"}, {"na', '["lab-1"]', '{"machines": null}'):
            with self.subTest(damaged):
                run = self.flow(NVME, answers={"name": "lab-1"}, history=damaged)
                shown = self.wait(run, "form")
                self.assertRegex(shown["problem"], "machines.json .+ damaged")
                self.assertEqual((shown["name"], self.machine.installed), ("", []))
                self.begin(run, {"name": "lab-7", "disk": shown["disks"][0]["path"], "bundle": []})
                self.wait(run, "done")
                folder = pathlib.Path(self.root, "agos")
                self.assertEqual((folder / "machines.damaged-1.json").read_text(), damaged)
                self.assertEqual([m["name"] for m in json.loads((folder / "machines.json").read_text())["machines"]], ["lab-7"])

    def test_a_serial_that_repeats(self):
        """Cheap disks and virtual machines can all have the same one."""
        serial = "1"
        one = {**WINDOWS, "serial": serial}
        run = self.flow(one, answers={"name": "lab-1"}, history=json.dumps({"machines": [{"name": "agos-3", "serial": serial}]}))
        # The test network knows agos-3.
        self.assertEqual(self.wait(run, "ask")["disks"][0]["name"], "lab-1")
        twice = [{"name": "lab-1", "serial": serial}, {"name": "lab-2", "serial": serial}]
        run = self.flow(one, answers={"name": "lab-1"}, history=json.dumps({"machines": twice}))
        self.assertEqual(self.wait(run, "ask")["disks"][0]["name"], "lab-3")

    def test_two_sticks(self):
        run = self.flow(NVME, answers={})
        self.wait(run, "done")
        run = flow.Flow(self.machine, BUNDLE, PRESETS)
        self.machine.sticks, self.machine.installed = [STICK, {**STICK, "name": "sdz"}], []
        run.start()
        self.assertEqual((run.screen, self.machine.installed), ("two-sticks", []))

    def test_the_network_watcher_goes_on(self):
        run = self.flow(NVME)
        answers = iter([ValueError("no date"), RuntimeError()])

        def probe():
            for error in answers:
                raise error
            return time.time()

        self.machine.probe = probe
        run.network = {"state": "waiting", "error": None}
        end = time.monotonic() + 15
        while next(answers, None) or run.network["state"] != "ok":
            self.assertLess(time.monotonic(), end)
            time.sleep(0.1)

    def test_another_disk_with_agos(self):
        run = self.flow(AGOS, NVME, answers={})
        self.wait(run, "agos")
        run.again()
        with self.assertRaises(saved.Bad) as error:
            self.begin(run, {"disk": "/dev/nvme0n1"})
        self.assertIn("has agOS too", str(error.exception))
        self.assertEqual((run.screen, self.machine.installed), ("ask", []))
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "done")

    def test_a_machine_that_is_installed_again_keeps_its_name(self):
        run = self.flow({**AGOS, "serial": "S7"}, answers={"name": "agos-1"})
        self.wait(run, "agos")
        run.machines = [{"name": "agos-1"}, {"name": "agos-2", "serial": "S7"}]
        run.again()
        self.assertEqual(run.state()["disks"][0]["name"], "agos-2")
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "agos-2")

    def test_broken_answers_give_the_form(self):
        run = self.flow(NVME, half='{"version": 1, "na')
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

    def test_a_wifi_that_comes_back_later(self):
        run = self.flow(NVME, answers={}, secrets={"wifi": {"ssid": "home", "password": "wifi-password"}}, online=False)
        run.pause, tries = 0.05, []
        run.wait_for_network = lambda seconds, real=run.wait_for_network: real(min(seconds, 2))

        def connect(ssid, password):
            tries.append(ssid)
            if len(tries) < 4:
                raise net.NoNetwork("home is not there now")
            self.machine.online = True

        self.machine.connect = connect
        self.wait(run, "done")
        self.assertEqual(tries, ["home"] * 4)

    def test_look_again_keeps_the_wifi_that_somebody_typed(self):
        run = self.flow(WINDOWS, secrets={"wifi": {"ssid": "old", "password": "wifi-password"}})
        self.wait(run, "form")
        run.join_wifi("new", "wifi-password")
        run.first_look()
        self.assertEqual(run.secrets["wifi"]["ssid"], "new")

    def test_the_serial_of_another_kind_of_disk(self):
        record = {"name": "lab-1", "serial": "S1", "disk": "Old disk, 500 GB"}
        run = self.flow(NVME, answers={"name": "lab-1"}, history=json.dumps({"machines": [record]}))
        shown = self.wait(run, "ask")
        self.assertRegex(shown["notice"], "same serial number as the one of lab-1")
        self.assertEqual((shown["disks"][0]["name"], self.machine.installed), ("lab-2", []))
        # The same disk: this is lab-1, and nobody has to say so.
        record["disk"] = flow.disk_text(shown["disks"][0])
        run = self.flow(NVME, answers={"name": "lab-1"}, history=json.dumps({"machines": [record]}))
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "lab-1")

    def test_what_the_last_page_promises(self):
        def full(*_):
            raise OSError("no space left")

        answers = {"disk": "/dev/sda", "name": "lab-1", "bundle": []}
        run = self.flow(WINDOWS)
        self.wait(run, "form")
        self.begin(run, answers)
        self.assertRegex(self.wait(run, "done")["kept"]["text"], "saved on the stick now. Start .+ installs by itself")
        run = self.flow(WINDOWS)
        self.wait(run, "form")
        run.join_wifi("home", "wifi-password")
        self.begin(run, answers)
        self.assertRegex(self.wait(run, "done")["kept"]["text"], "without the Wi-Fi password. .+ asks for the Wi-Fi first")
        run.keep(True, False)
        self.assertNotIn("asks for the Wi-Fi", run.state()["kept"]["text"])
        # Without a person, only what went wrong.
        for broken in (False, True):
            run = self.flow(WINDOWS, answers={"name": "lab-1"})
            self.wait(run, "ask")
            if broken:
                self.machine.stick.installed = full
            self.begin(run, {"disk": "/dev/sda"})
            text = self.wait(run, "done")["kept"]["text"]
            self.assertEqual(text, "The stick could not remember the name lab-1: no space left. The next computer could get the same one." if broken else "")

    def test_warnings(self):
        run = self.flow(WINDOWS)
        run.titles = {"goat2": "GOAT 2", "t3code": "T3 Code", "orca": "Orca", "git": "Git", "ssh": "SSH", "rust": "Rust", "c": "C and C++"}
        for bundle, says in (
            (["goat2", "git", "ssh", "tailscale"], []),
            (["claude-code"], []),
            (["goat2", "t3code", "ssh"], ["GOAT 2 and T3 Code cannot work on code without Git."]),
            (["goat2", "t3code", "orca", "ssh"], ["GOAT 2, T3 Code and Orca cannot work on code without Git."]),
            (["goat2", "git"], ["Without SSH, you can use GOAT 2 only at the machine itself."]),
            (["tailscale"], ["Without SSH, nobody can log in over Tailscale."]),
            (["rust"], ["Rust cannot build programs without C and C++."]),
            (["rust", "c"], []),
        ):
            self.assertEqual(run.warnings(bundle), says)
        self.wait(run, "form")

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
        self.begin(run, given)
        shown = self.wait(run, "failed")
        self.assertEqual(shown["error"], {"text": "the disk is broken: ***", "saved": True})
        log = pathlib.Path(self.root, "agos/install.log").read_text()
        self.assertIn("the key is ***", log)
        self.assertNotIn("tskey-test", log)
        self.machine.breaks = None
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "done")
        self.assertEqual(self.machine.installed[0][0]["name"], "a")

    def test_says_what_it_does_before_the_first_question(self):
        said, real = [], flow.Flow.say
        self.addCleanup(setattr, flow.Flow, "say", real)
        flow.Flow.say = lambda run, text: (real(run, text), said.append(run.state()["text"]))
        self.wait(self.flow(NVME, answers={"name": "agos-1"}), "done")
        self.assertEqual(said[:2], ["Reading the configuration on this stick", "Looking at the disks"])
        self.assertIn("Looking for machines that have this name already", said)

        def lsblk(*_, **__):
            return subprocess.CompletedProcess([], 0, json.dumps({"blockdevices": [{**NVME, "path": "/dev/not-there"}]}))

        self.addCleanup(setattr, disks.subprocess, "run", subprocess.run)
        disks.subprocess.run = lsblk
        read = []
        disks.scan(read.append)
        self.assertRegex(read[0], "^Reading .+, .+ [GT]B, to see if it is empty")

    def test_a_look_that_fails_is_on_the_page(self):
        real = Computer.__init__

        def blind(computer, *args):
            real(computer, *args)
            computer.blind = "lsblk is broken"

        self.addCleanup(setattr, Computer, "__init__", real)
        Computer.__init__ = blind
        run = self.flow(WINDOWS)
        shown = self.wait(run, "trouble")
        self.assertEqual(shown["error"]["text"], "lsblk is broken")
        self.machine.blind = None
        run.look_again()
        self.wait(run, "form")

    def test_an_error_in_an_answer_is_an_answer_too(self):
        run = self.flow(WINDOWS)
        self.wait(run, "form")
        server = page.serve(run, None, 0)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def ask(path, body=None, host=None):
            kind = {"Content-Type": "application/json", **({"Host": host} if host else {})}
            request = urllib.request.Request(f"http://127.0.0.1:{server.server_port}{path}", body, kind)
            try:
                with urllib.request.urlopen(request) as answer:
                    return answer.status, json.load(answer)
            except urllib.error.HTTPError as error:
                with error:
                    return error.code, json.load(error)

        self.assertEqual(ask("/api/state")[1]["screen"], "form")
        for host in ("evil.example", f"localhost:{server.server_port}", "127.0.0.1"):
            self.assertEqual(ask("/api/state", None, host)[0], 403)
            self.assertEqual(ask("/api/disks", b"{}", host)[0], 403)
        self.machine.memory = lambda: {}["family"]
        for _ in range(3):
            self.assertEqual(ask("/api/state"), (500, {"error": "KeyError: 'family'"}))
        self.assertEqual("\n".join(run.log).count("Traceback"), 1)
        self.machine.blind = "lsblk is broken"
        self.assertEqual(ask("/api/disks", b"{}"), (500, {"error": "OSError: lsblk is broken"}))

    def test_zero_option_defaults_from_disk_only(self):
        """A single-screen confirm sends only disk + seen; flow fills defaults and auto-imports *.pub."""
        bundle = [{"title": "All", "items": [
            {"id": "ssh", "title": "SSH", "default": True, "packages": []},
            {"id": "codex", "title": "Codex", "default": True, "packages": ["codex"]},
            {"id": "rust", "title": "Rust", "default": False, "packages": ["rustc"]},
        ]}]
        # Without *.pub on stick -> SSH off automatically, defaults on, auto_update on.
        run = self.flow(WINDOWS)
        run.bundle = bundle
        run.known = {i["id"] for g in bundle for i in g["items"]}
        self.wait(run, "form")
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "done")
        installed = self.machine.installed[0][0]
        self.assertEqual((installed["name"], installed["bundle"], installed["ssh_keys"], installed["auto_update"]),
                         ("agos-1", ["codex"], [], True))
        # With *.pub on stick -> SSH enabled automatically with that key.
        pathlib.Path(self.root, "me.pub").write_text(KEY + " me@laptop\n")
        run = self.flow(WINDOWS)
        run.bundle = bundle
        run.known = {i["id"] for g in bundle for i in g["items"]}
        self.wait(run, "form")
        self.begin(run, {"disk": "/dev/sda"})
        self.wait(run, "done")
        installed = self.machine.installed[0][0]
        self.assertEqual((installed["bundle"], installed["ssh_keys"]), (["ssh", "codex"], [KEY + " me@laptop"]))

    def test_refuses_two_installs_and_a_disk_that_is_gone(self):
        run = self.flow(WINDOWS)
        self.wait(run, "form")
        # The second one is the stick itself.
        for path in ("/dev/sdz", "/dev/sdb"):
            self.begin(run, {"disk": path, "bundle": []})
            self.assertEqual((run.screen, self.machine.installed), ("ask", []))
        run.screen = "working"
        with self.assertRaises(saved.Bad):
            self.begin(run, {"disk": "/dev/sda", "bundle": []})


if __name__ == "__main__":
    unittest.main()
