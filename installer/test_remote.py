"""What an install over SSH decides: which files go where, when it refuses, and which config it takes.
No SSH and no disks. The VMs are in dev/tests/remote.py."""

import argparse
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
import threading
import time
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE / "over_ssh"), str(HERE / "stick"), str(HERE.parent / "dev/tests")]
import config  # noqa: E402
import files  # noqa: E402
import live  # noqa: E402
import parts  # noqa: E402
import plan  # noqa: E402
import probe  # noqa: E402

loader = importlib.machinery.SourceFileLoader("remote", str(HERE / "remote"))
remote = importlib.util.module_from_spec(importlib.util.spec_from_loader("remote", loader))
loader.exec_module(remote)
REAL_RUN = subprocess.run
RULES = files.parse((HERE / "files.tsv").read_text())
# The words of grub-mkconfig in Debian 13 and Ubuntu 24.04.
RESET = """if [ "${next_entry}" ] ; then
   set default="${next_entry}"
   set next_entry=
   save_env next_entry
   set boot_once=true
"""


# What `watch` says of a machine where nothing has happened.
STATE = dict(step="", error="", got=False, accepted=False, on_disk=False, used=False, cut_off=False)
# Of nobody.
KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI" + "B" * 42 + "E"


def ready():
    return dict(
        user="user", name="studio", timezone="Etc/UTC", arch="x86_64", firmware="bios", system="Debian", model="Disk", home="/home/user", home_is_folder=True,
        root_fs="ext4", root_uuid="abcd-123", boot_type="part", boot_fs="ext4", boot_free=1024**3, root_free=9 * 1024**3, grub=True, resets=True, serial="test1",
        disk="/dev/disk/by-id/virtio-test1", size=40 * 1024**3, internal=True, arrays=[], root_disks=1, sector=512, unique=True, encrypted=False, secure_boot=False,
        nic="eth0", wifi=False, virtual=False, dhcp=True, mem=7600, filesystems=[], problems=[], others=[], elsewhere=[], also_agos=[], containers=[], ports=[], host_network=[], podman=False, host_key="ssh-ed25519 test", keys=[KEY],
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
        # GRUB 2.14, in Ubuntu 26.04.
        newer = RESET.replace("   save_env next_entry\n", '''   if [ "${env_block}" ] ; then
     save_env -f "${env_block}" next_entry
   else
     save_env next_entry
   fi
''')
        self.assertTrue(probe.reset_once(newer, "next_entry=\n"))
        self.assertFalse(probe.reset_once(newer, "env_block=512+1\n"))
        self.assertFalse(probe.reset_once(newer.replace("     save_env next_entry\n", "")))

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

    def test_ports_of_containers_come_with_their_line_for_the_config(self):
        def at(port, address=""):
            return [{"HostIp": address, "HostPort": port}]

        ports = {
            "web": {"80/tcp": at("8080", "0.0.0.0") + at("8080", "::"), "443/tcp": at("8443", "192.0.2.7"), "53/udp": at("5353"), "90/tcp": [{"HostPort": "9000-9002"}], "91/tcp": at("9100-9100")},
            # Only this machine reaches them, or nobody knows the number before the start, or the config has another word for it.
            "db": {"1/tcp": at("5432", "127.0.0.1"), "2/tcp": at("5433", "::1"), "3/tcp": at("5434", "127.0.0.9"), "4/tcp": at(""), "5/tcp": None, "6/sctp": at("7000"), "7/tcp": at("22", "192.0.2.7")},
            # One that cannot be read does not hide the next.
            "odd": {"1/tcp": at("x"), "2/tcp": at("70000"), "3/tcp": at("1", "here"), "4/tcp": [7], "5/tcp": at("9-8"), "6/tcp": at(5), "7": at("6"), "8/tcp": at("8081")},
        }  # fmt: skip
        with TemporaryDirectory() as root:
            for name, bindings in ports.items():
                folder = Path(root, "var/lib/docker/containers", name * 9)
                folder.mkdir(parents=True)
                (folder / "config.v2.json").write_text(json.dumps({"Name": "/" + name}))
                (folder / "hostconfig.json").write_text(json.dumps({"NetworkMode": "bridge", "PortBindings": bindings}))
            for number, text in enumerate(("broken", "null", "[]", '{"PortBindings": null}', '{"PortBindings": [1]}', None)):
                folder = Path(root, f"var/lib/docker/containers/{number}")
                folder.mkdir()
                (folder / "config.v2.json").write_text("[]")
                if text:
                    (folder / "hostconfig.json").write_text(text)
            everything = probe.look_at_ports("/home/user", root)
        found = everything.pop("ports")
        self.assertEqual(everything, dict(host_network=[], podman=False))
        self.assertEqual(found, [["odd", 8081, 8081, "tcp"], ["web", 5353, 5353, "udp"], ["web", 8080, 8080, "tcp"], ["web", 8443, 8443, "tcp"], ["web", 9000, 9002, "tcp"], ["web", 9100, 9100, "tcp"]])
        text = "\n".join(plan.describe(dict(ready(), ports=found + [["other", 8080, 8080, "tcp"]])))
        self.assertIn("odd 8081, web 5353/udp, web 8080, web 8443, web 9000-9002, web 9100, other 8080\n", text)
        # A port twice is an error in the config.
        self.assertIn(" open_ports: [8080, 8081, 8443, 9100]\n", text)
        self.assertIn(" parts: [Part { ports: [Port { number: 5353, udp: true }, Port { number: 9000, to: 9002 }] }]", text)
        self.assertNotIn("parts:", "\n".join(plan.describe(dict(ready(), ports=found[:1]))))
        self.assertNotIn("open_ports", "\n".join(plan.describe(dict(ready(), ports=found[1:2]))))
        self.assertNotIn("Closed", "\n".join(plan.describe(ready())))

    def test_the_plan_says_which_ports_it_cannot_list(self):
        for store in ("var/lib/containers/storage", "home/user/.local/share/containers/storage"):
            with self.subTest(store=store), TemporaryDirectory() as root:
                folder = Path(root, "var/lib/docker/containers/0123")
                folder.mkdir(parents=True)
                (folder / "config.v2.json").write_text('{"Name": "/proxy"}')
                # Docker ignores a published port here.
                (folder / "hostconfig.json").write_text('{"NetworkMode": "host", "PortBindings": {"80/tcp": [{"HostIp": "", "HostPort": "8080"}]}}')
                names = Path(root, store, "overlay-containers/containers.json")
                names.parent.mkdir(parents=True)
                names.write_text("[]")
                self.assertFalse(probe.look_at_ports("/home/user", root)["podman"])
                names.write_text('[{"id": "11", "names": ["web"]}]')
                found = probe.look_at_ports("/home/user", root)
            self.assertEqual(found, dict(ports=[], host_network=["proxy"], podman=True))
            text = "\n".join(plan.describe(dict(ready(), **found)))
            self.assertRegex(text, "Closed +every port of proxy: .* network of the machine.* needs a line in the config")
            self.assertRegex(text, "Closed +ports of Podman containers.* not read.*podman ps.* before the erase")
            self.assertNotIn("open_ports", text)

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

    def test_an_own_config_with_folders_is_refused_with_the_reason(self):
        link = dict(path="/etc/tmpfiles.d/agos-old-home.conf", text="L /home/user - - - - /home/agent\n")
        machine = dict(name="studio", ssh=True, ssh_keys=[KEY], boot={"Bios": {"disk": ready()["disk"]}}, files=[link], services=[])
        folder = {"path": ".config/night", "from": "themes/night"}
        self.assertEqual(plan.wrong_config(ready(), [dict(machine, home=dict(folders=[]))]), [])
        said = plan.wrong_config(ready(), [dict(machine, home=dict(folders=[folder]))])
        self.assertEqual(len(said), 1)
        self.assertIn("home.folders", said[0])


def asks(**given):
    return argparse.Namespace(**dict(dict(erase=None, config=None, discard_agos=False, start_agos=False), **given))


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
        ready_now, erasing = dict(STATE, phase="ready", step="", error=""), dict(STATE, phase="erasing", step="base", error="")
        self.in_memory(ready_now, erasing, 255)
        self.assertTrue(self.in_memory(ready_now, erasing, 0).record["erased"])

    def test_an_old_failure_does_not_end_a_new_try(self):
        # What `watch` has said last can be from before.
        machine = Fake(self.folder, dict(id="1", facts=ready()), "memory", ["root"], dict(STATE, phase="failed", step="", error=""))
        watch = mock.Mock(now=dict(STATE, id="1", phase="failed", step="", error="of the first try"))
        watch.state.side_effect = lambda *_: watch.now
        watch.silent.side_effect = [0, 99]
        with mock.patch.object(remote, "Watch", return_value=watch), mock.patch.object(remote, "live", return_value=answer()), mock.patch.object(remote, "prepare"):
            remote.in_memory(machine, "test1")

    def test_only_the_machine_knows_that_it_is_erased(self):
        machine = Fake(self.folder, dict(id="1", facts=ready()))
        before, after = dict(STATE, phase="ready", step="", error=""), dict(STATE, phase="ready", step="", error="the config is wrong")
        with self.assertRaisesRegex(remote.Stop, "back to the old Linux"):
            self.in_memory(before, after, 0)
        machine = remote.Machine("user", "studio", self.folder)
        self.assertNotIn("erased", machine.record)
        # And the next run finds the old Linux, whatever the last one thought.
        for record in (machine.record, dict(machine.record, erased=1), dict(machine.record, asked=1)):
            machine = Fake(self.folder, record, "linux", ["user"])
            with mock.patch.object(remote, "make_plan", return_value=ready()) as looked:
                remote.work(machine, asks())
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
                    remote.work(machine, asks())
                    remote.work(machine, asks(erase="test1"))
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

    def test_nobody_restarts_a_machine_that_is_erased(self):
        # The same machine by its address, so without the notes of the name that began it.
        begun = self.folder / "studio"
        begun.mkdir()
        (begun / "machine.json").write_text(json.dumps(dict(id="1", facts=ready())))
        other = self.folder / "address"
        other.mkdir()
        for phase in ("ready", "erasing", "failed", "done", "recovery"):
            for record in ({}, dict(id="2", facts=ready())):
                with self.subTest(phase=phase, record=record):
                    state = dict(STATE, id="1", phase=phase, step="", error="", used=False)
                    machine = Fake(other, record, "memory", ["root"], state)
                    watch = mock.Mock(now=state)
                    watch.state.return_value = state
                    with mock.patch.object(remote, "Watch", return_value=watch), self.assertRaises(remote.Stop) as stop:
                        remote.work(machine, asks(erase="test1"))
                    self.assertIn("Do not restart it", str(stop.exception))
                    self.assertNotIn("or restart", str(stop.exception))
                    self.assertIn("studio", str(stop.exception))

    def test_new_work_in_agos_is_not_erased(self):
        state = dict(STATE, id="1", phase="recovery", step="", error="", used=True, got=True, accepted=False)
        watch = mock.Mock(now=state)
        watch.state.return_value = state
        watch.silent.return_value = 99
        for given, begins in (({}, False), (dict(erase="test1"), False), (dict(erase="test1", discard_agos=True), True), (dict(start_agos=True), False)):
            for used in (True, False):
                with self.subTest(given=given, used=used):
                    state["used"] = used
                    machine = Fake(self.folder, dict(id="1", facts=ready(), erased=1, files="x"), "memory", ["root"], state)
                    machine.run = mock.Mock(side_effect=lambda who, what, *_, **__: answer(out=b'[["~/code/new", 3]]' if "newer" in what else json.dumps(state).encode()))
                    said = ""
                    with mock.patch.object(remote, "Watch", return_value=watch), mock.patch.object(remote, "prepare"), \
                            mock.patch.object(remote, "begin_install") as install, mock.patch.multiple(remote, wait_for_agos=mock.DEFAULT, on_agos=mock.DEFAULT):  # fmt: skip
                        try:
                            remote.work(machine, asks(**given))
                        except remote.Stop as stop:
                            said = str(stop)
                    self.assertEqual(install.called, begins or bool(given.get("erase")) and not used)
                    if used and not begins and not given.get("start_agos"):
                        self.assertIn("~/code/new", said)
                        self.assertIn("--start-agos", said)
                    asked = [call.args[1] for call in machine.run.call_args_list]
                    self.assertEqual(any("start-agos" in a for a in asked), bool(given.get("start_agos")))
        # Also when this command has waited for agOS all the time.
        state["used"] = True
        with self.assertRaisesRegex(remote.Stop, "--start-agos"):
            remote.wait_for_agos(machine)

    def machine(self, answers, looks=(), **record):
        """It gives `answers` to what it is asked, in turn: the words in the question, and the answer."""
        machine, left = Fake(self.folder, dict(dict(id="1", facts=ready(), files=str(self.folder), left=0, copy_seconds=0), **record)), list(answers)

        def run(who, command, *_, **__):
            self.assertTrue(left, f"one question too much: {command}")
            words, given = left.pop(0)
            self.assertIn(words, command)
            return given

        machine.run, machine.look, machine.left = run, mock.Mock(side_effect=looks), left
        return machine

    def test_a_machine_that_restarts_is_asked_again(self):
        """It answers for some seconds after it was told to restart, and then the connection ends in the middle of a question."""
        lost, memory = answer(255, err=b"Connection closed"), ("memory", "root")
        machine = self.machine([("state.json", lost), ("state.json", answer(out=remote_state(dict(STATE, phase="done"))))],
                               [memory, memory, (None, "no answer"), ("agos", "agent")])  # fmt: skip
        remote.wait_for_agos(machine)
        self.assertEqual((machine.look.call_count, machine.left), (4, []))
        with self.assertRaisesRegex(remote.Stop, "No such file"):
            remote.wait_for_agos(self.machine([("state.json", answer(1, err=b"cat: No such file"))], [memory]))

    def test_start_agos_ends_in_agos_also_without_an_answer(self):
        watch = mock.Mock(now=dict(STATE, id="1", phase="recovery", used=True))
        watch.state.return_value = watch.now
        with mock.patch.object(remote, "Watch", return_value=watch):
            remote.in_memory(self.machine([("start-agos", answer(255, err=b"Connection closed"))]), None, start=True)
            with self.assertRaisesRegex(remote.Stop, "no agOS that could start"):
                remote.in_memory(self.machine([("start-agos", answer(1, err=b"there is no agOS that could start"))]), None, start=True)

    def test_a_machine_that_leaves_the_installer_says_nothing(self):
        """After the erase, only agOS or this installer can come. Before it, the old Linux comes back."""
        watch = mock.Mock(now=None)
        watch.state.return_value = None
        with mock.patch.object(remote, "Watch", return_value=watch):
            remote.in_memory(self.machine([], erased=1), None)
            with self.assertRaisesRegex(remote.Stop, "says nothing"):
                remote.in_memory(self.machine([]), None)

    def test_the_installer_starts_also_when_the_connection_ends_first(self):
        system = self.folder / "system"
        system.mkdir()
        for name in ("store.squashfs", "cmdline", "state"):
            (system / name).write_text("x")
        before = [("install -d", answer()), ("rm -f", answer()), ("boot_id", answer(out=b"a"))]
        for given, says in ((answer(255, err=b"Connection closed"), None), (answer(1, err=b"this is not the machine of the plan"), "not the machine of the plan")):
            with self.subTest(says=says), mock.patch.multiple(remote, make_state=mock.Mock(return_value=system / "state"), send=mock.DEFAULT, get_early=mock.DEFAULT), \
                    self.assertRaisesRegex(remote.Stop, says) if says else contextlib.nullcontext():  # fmt: skip
                remote.start_installer(self.machine([*before, ("bash -s", given)], [("memory", "root")]), system, dict.fromkeys(("store.squashfs", "kernel", "initrd"), "0"), None)

    def test_agos_can_restart_before_all_of_the_home_folder_is_there(self):
        """A lost connection never means that all is done. Each question of on_agos can be the one without an answer."""
        (self.folder / "home.tar.zst").write_text("x")
        archives = dict(home=dict(sha256=remote.sha256_of(self.folder / "home.tar.zst")))
        # confirm.sh can take the installer away at any time, so a later try finds less to ask.
        questions = [("remote.json", answer(out=b'{"id": "1", "everything": false}')), ("sshd.service", answer(out=b"@60")), ("put-back", answer()), ("start --no-block", answer()),
                     ("test ! -e", answer()), ("agos-check", answer()), ("not-put-back", answer())]  # fmt: skip
        for broken, (words, _) in enumerate(questions):
            for code, again in ((255, True), (1, words in ("start --no-block", "test ! -e"))):
                if code == 1 and words == "remote.json":
                    continue  # An agOS that nobody here has installed.
                with self.subTest(words=words, code=code):
                    asked, lost = [], [broken]

                    def reply(command):
                        at = next(i for i, (w, _) in enumerate(questions) if w in command and not (w == "put-back" and "not-put-back" in command and "tar" not in command))
                        asked.append(questions[at][0])
                        if lost == [at]:
                            lost.clear()
                            return answer(code, err=b"it says no")
                        return questions[at][1]

                    machine = self.machine([], [("agos", "agent")] * 3, archives=archives)
                    machine.run = lambda who, command, *_, **__: reply(command)
                    real = subprocess.run
                    with mock.patch.object(machine, "command", lambda who, command, **_: ["ssh", command]), \
                            mock.patch.object(remote.subprocess, "run", side_effect=lambda words, **how: reply(words[1]) if words[0] == "ssh" else real(words, **how)):  # fmt: skip
                        if again:
                            remote.work(machine, asks())
                            self.assertTrue(machine.record["finished"])
                            self.assertEqual(asked[-1], "not-put-back")
                        else:
                            with self.assertRaises(remote.Stop):
                                remote.work(machine, asks())

    def test_agos_can_have_another_address(self):
        now = dict(STATE, phase="done", step="", error="", next_address="192.0.2.77")
        machine = self.in_memory(dict(STATE, phase="ready", step="", error=""), now, 0)
        self.assertIn("192.0.2.77", machine.addresses())

    def test_agos_has_the_usual_port_for_every_user(self):
        """The old Linux can have had another one, and its user can have the name that agOS or the installer has."""
        for user, what in (("agent", "agos"), ("root", "memory"), ("user", "agos")):
            with self.subTest(user=user):
                folder = self.folder / user
                folder.mkdir()
                (folder / "known_hosts").write_text("agos-machine ssh-ed25519 test\n")
                machine, asked = remote.Machine(user, "studio", folder), []
                machine.record = dict(id="1", facts=ready())

                def run(command, asked=asked, what=what, **_):
                    asked.append(command)
                    return answer(out=what.encode()) if "Port=22" in command else answer(255, err=b"Connection refused")

                with mock.patch.object(remote.subprocess, "run", side_effect=run):
                    self.assertEqual(machine.look([user])[0], what)
                # Its host key still says who it is, on each port.
                for command in asked:
                    self.assertIn("StrictHostKeyChecking=yes", command)
                    self.assertIn("HostKeyAlias=agos-machine", command)

    def test_a_failed_install_is_called_that(self):
        state = dict(STATE, phase="failed", step="", error="no space")
        machine = Fake(self.folder, dict(id="1", facts=ready(), files="x"), "memory", ["root"], state)
        with self.assertRaisesRegex(remote.Stop, "the install failed: no space"):
            remote.wait_for_agos(machine)

    def test_the_next_try_has_the_program_and_the_config_of_now(self):
        """Somebody has found the cause of the failure, and has changed it on this computer."""
        own = self.folder / "mine/config"
        (own.parent / "schema").mkdir(parents=True)
        own.mkdir()
        (own / "package.blood").write_text("the right one")
        (own.parent / "workspace.blood").touch()
        sent = []
        for phase in ("failed", "recovery"):
            for given, noted in ((own, None), (None, str(own))):
                with self.subTest(phase=phase, noted=noted):
                    state = dict(STATE, id="1", phase=phase)
                    machine = Fake(self.folder, dict(id="1", facts=ready(), erased=1, config=noted), "memory", ["root"], state)
                    real, machine.run = machine.run, mock.Mock(side_effect=lambda who, what, data=None, *_: sent.append((what, data)) or real(who, what))
                    watch = mock.Mock(now=state)
                    watch.state.return_value, watch.silent.return_value = state, 99
                    with mock.patch.object(remote, "Watch", return_value=watch), mock.patch.object(remote, "begin_install") as install, mock.patch.object(remote, "prepare"):
                        remote.in_memory(machine, "test1", own_config=given)
                    self.assertTrue(install.called)
                    what, data = next(((w, d) for w, d in sent if d), ("", b""))
                    self.assertIn("live.py renew", what)
                    with remote.tarfile.open(fileobj=io.BytesIO(data)) as tar:
                        self.assertEqual(tar.extractfile("config/config/package.blood").read(), b"the right one")
                        self.assertEqual(tar.extractfile("program/live.py").read(), (HERE / "over_ssh/live.py").read_bytes())
                    sent.clear()
                    self.assertEqual(machine.record["config"], str(own))

    def test_a_failure_before_the_erase_brings_the_old_linux_back(self):
        machine = Fake(self.folder, dict(id="1", facts=ready()), "memory", ["root"])
        reason = "the tailnet does not take the login of this machine"
        for phase, says in (("ready", "back to the old Linux"), ("recovery", f"{reason}. studio stays in the installer")):
            with self.subTest(phase=phase), mock.patch.object(remote, "follow_steps", return_value=(1, reason)), \
                    mock.patch.object(remote, "back_to_linux", side_effect=remote.Stop("back to the old Linux")) as back, \
                    self.assertRaisesRegex(remote.Stop, says):  # fmt: skip
                remote.prepare(machine, None, dict(STATE, phase=phase))
            self.assertEqual(back.called, phase == "ready")

    def test_a_restart_during_the_install(self):
        state = dict(STATE, id="1", phase="recovery", on_disk=True, cut_off=True)
        machine = Fake(self.folder, dict(id="1", facts=ready(), erased=1, files="x"), "memory", ["root"], state)
        with self.assertRaisesRegex(remote.Stop, "restarted during the install"):
            remote.wait_for_agos(machine)
        watch = mock.Mock(now=state)
        watch.state.return_value = state
        with mock.patch.object(remote, "Watch", return_value=watch), self.assertRaisesRegex(remote.Stop, "no agOS on its disk"):
            remote.in_memory(machine, None, start=True)

    def test_a_restart_while_this_command_follows_the_install(self):
        """The connection comes back to the installer on the new disk, and that one does nothing by itself."""
        for begun in ("ready", "failed", "erasing"):
            for used, says in ((False, "restarted during the install"), (True, "--start-agos")):
                with self.subTest(begun=begun, used=used):
                    first = dict(STATE, id="1", boot="a", phase=begun)
                    now = dict(STATE, id="1", boot="b", phase="recovery", on_disk=True, cut_off=not used, used=used)
                    machine = Fake(self.folder, dict(id="1", facts=ready(), erased=1, files="x"), "memory", ["root"], first)
                    real = machine.run
                    machine.run = lambda who, what, *more, **how: answer(out=b"[]") if "newer" in what else real(who, what, *more, **how)
                    watch = mock.Mock(now=now)
                    watch.state.return_value, watch.silent.return_value = first, 0
                    found = []

                    def follow():
                        try:
                            remote.in_memory(machine, "test1")
                        except remote.Stop as stop:
                            found.append(str(stop))

                    with mock.patch.multiple(remote, Watch=mock.Mock(return_value=watch), prepare=mock.DEFAULT, renew=mock.DEFAULT, begin_install=mock.DEFAULT):
                        thread = threading.Thread(target=follow, daemon=True)
                        thread.start()
                        thread.join(3)
                    watch.silent.return_value = 99
                    self.assertTrue(found, "it waits for ever")
                    self.assertIn(says, found[0])

    def test_the_other_machine_runs_nothing_here(self):
        machine = remote.Machine("user", "studio", self.folder)
        for bad in ("$(touch x)", "192.0.2.1;id", "fe80::1%;id", "-oProxyCommand=id", "", None):
            machine.record = dict(facts=dict(address=bad, tailnet_address=bad), next_address=bad)
            self.assertEqual(machine.addresses(), [None])
        machine.record = dict(facts=dict(address="192.0.2.5"))
        self.assertEqual(machine.addresses(), [None, "192.0.2.5"])

    def test_a_name_with_any_bytes(self):
        facts = dict(ready(), address="", files=dict(ready()["files"], kept=[["/srv/\udcff\udcfe", 5, 1]]))
        machine = remote.Machine("user", "studio", self.folder)
        out = io.TextIOWrapper(io.BytesIO(), encoding="utf-8")
        with mock.patch.object(remote, "probe", return_value=facts), contextlib.redirect_stdout(out):
            remote.make_plan(machine, None)
        out.flush()
        self.assertIn(b"/srv/", out.buffer.getvalue())

    def test_a_disk_that_gives_nothing_more(self):
        machine = remote.Machine("user", "studio", self.folder)
        machine.watch = mock.Mock(now=dict(step="Copy"))
        with mock.patch.object(machine, "command", return_value=["sh", "-c", "echo some; exec sleep 60"]), mock.patch.object(remote, "STUCK", 1, create=True):
            began = time.monotonic()
            found = []
            thread = threading.Thread(target=lambda: found.append(remote.fetch(machine, "home", self.folder)), daemon=True)
            thread.start()
            thread.join(10)
        self.assertTrue(found, "it waits for ever")
        self.assertLess(time.monotonic() - began, 10)
        self.assertIsNone(found[0][0])
        self.assertIn("has given nothing", found[0][1])

    def test_another_host_key_deletes_no_copy(self):
        (self.folder / "files-1").mkdir()
        machine = remote.Machine("user", "studio", self.folder)
        with mock.patch.object(machine, "run", return_value=answer(255, err=b"@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @")):
            with self.assertRaises(remote.Stop) as stop:
                machine.look(["user"])
        self.assertIn("files-1", str(stop.exception))
        self.assertIn("move", str(stop.exception))
        self.assertNotIn("right, delete", str(stop.exception))


def device(name, kind="part", fs=None, uuid=None, children=(), **more):
    return dict({"name": f"/dev/{name}", "maj:min": name, "type": kind, "size": 10**10, "rm": False, "ro": False, "tran": None, "fstype": fs, "uuid": uuid, "parttype": None,
                 "serial": None, "model": None, "log-sec": 512, "label": None, "children": list(children)}, **more)  # fmt: skip


class Disks(unittest.TestCase):
    """What the probe finds on made-up disks."""

    def look(self, *disks, volumes=(), groups=None):
        """`disks` as lsblk shows them. `volumes` are (group, name, active)."""
        members = [p["name"] for d in disks for p in probe.family(d) if p["fstype"] == "LVM2_member"]
        groups = {m: "vg" for m in members} if groups is None else groups

        def output(command, *_, **__):
            if command == "lsblk":
                return json.dumps(dict(blockdevices=disks))
            if command == "pvs":
                return json.dumps(dict(report=[dict(pv=[dict(pv_name=n, vg_name=g) for n, g in groups.items()])]))
            return json.dumps(dict(report=[dict(lv=[dict(vg_name=g, lv_name=n, lv_active=a) for g, n, a in volumes])]))

        problems = []
        at = {"root": [("/", "")], "home": [("/home", "")], "sda2": [("/boot", "")]}
        with mock.patch.object(probe, "output", output), mock.patch.object(probe, "mounts", return_value=at):
            return probe.look_at_disks(problems), problems

    def disk(self, *more, volumes=(), name="sda", root="root"):
        lvm = device(f"{name}3", fs="LVM2_member", uuid="pv", children=[device(root, "lvm", "ext4", "u-root"), device(root.replace("root", "home"), "lvm", "xfs", "u-home"), *volumes])
        return device(name, "disk", serial="test1", children=[device(f"{name}1", parttype=probe.GRUB_ONLY), device(f"{name}2", fs="ext4", uuid="u-boot"), lvm, *more])

    ACTIVE = (("vg", "root", "active"), ("vg", "home", "active"))

    def test_a_usual_server(self):
        zram = device("zram0", "disk", "swap", "u-swap")
        found, problems = self.look(self.disk(), zram, volumes=self.ACTIVE)
        self.assertEqual(problems, [])
        self.assertEqual([(f["at"], f["fs"]) for f in found["filesystems"]], [("/boot", "ext4"), ("/home", "xfs")])
        # The frame around the logical partitions of an old table has nothing in it.
        self.assertEqual(self.look(self.disk(device("sda4", parttype="0x5")), volumes=self.ACTIVE)[1], [])

    def test_what_has_no_name_is_not_erased(self):
        inside = device("guest1", "part", "ext4", "u-guest")
        for disk, volumes, groups, phrase in (
            (self.disk(volumes=[device("guest", "lvm", children=[inside])]), self.ACTIVE, None, "/dev/guest "),
            (self.disk(device("sda4")), self.ACTIVE, None, "/dev/sda4 "),
            (self.disk(volumes=[device("guest", "lvm", "LVM2_member", "u-pv")]), self.ACTIVE, {"/dev/sda3": "vg"}, "/dev/guest has volumes"),
            (self.disk(), (*self.ACTIVE, ("vg", "old", "")), None, "vg/old is not active"),
            (self.disk(), self.ACTIVE, {"/dev/sda3": "vg", "/dev/sdb1": "vg"}, "/dev/sdb1"),
        ):
            with self.subTest(phrase):
                problems = self.look(disk, volumes=volumes, groups=groups)[1]
                self.assertTrue(any(phrase in p for p in problems), problems)
        with mock.patch.object(probe, "output", side_effect=OSError):
            problems = []
            probe.look_at_volumes([device("sda3", fs="LVM2_member")], problems)
            self.assertEqual(len(problems), 1)

    def test_a_copy_of_the_disk_beside_it(self):
        twin = device("sdb", "disk", serial="other", children=[device("sdb2", fs="ext4", uuid="u-boot")])
        problems = self.look(self.disk(), twin, volumes=self.ACTIVE)[1]
        self.assertTrue(any("same UUID" in p and "/dev/sdb2" in p for p in problems), problems)

    def test_a_home_folder_from_somewhere_else(self):
        with TemporaryDirectory() as home:
            problems = []
            probe.look_at_home(home, {os.lstat(home).st_dev}, problems)
            self.assertEqual(problems, [])
            probe.look_at_home(home, {1}, problems)
            self.assertEqual(len(problems), 1)


class Live(unittest.TestCase):
    """live.py, with programs that do nothing."""

    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.commands, self.mounted, self.serial, self.broken = [], [], "test1", None
        two = [dict(uuid="u-home", fs="xfs", at="/home"), dict(uuid="u-boot", fs="ext4", at="/boot")]
        (self.folder / "facts.json").write_text(json.dumps(dict(ready(), id="1", uid=1, gid=1, client_id="", filesystems=two)))
        for patch in (
            mock.patch.multiple(live, WORK=str(self.folder), OLD="/old", run=self.run_, RECOVERY=False),
            mock.patch.object(live, "KERNEL", str(self.folder), create=True),
            mock.patch.object(live.os.path, "ismount", lambda path: path in self.mounted),
            mock.patch.object(live, "ADOPTED", str(self.folder / "adopted")),
            mock.patch.object(live.os, "makedirs", lambda path, *how, real=os.makedirs, **more: real(path, *how, **more) if str(path).startswith(str(self.folder)) else None),
            mock.patch.object(live.subprocess, "run", side_effect=lambda *_, **__: answer()),
            mock.patch.object(live.time, "sleep"), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()),
        ):  # fmt: skip
            patch.__enter__()
            self.addCleanup(patch.__exit__, None, None, None)

    def run_(self, *command, **_):
        self.commands.append(command)
        if command[0] == "lsblk":
            return json.dumps(dict(blockdevices=[dict(path=command[-1], type="lvm", serial=None, children=[dict(path="/dev/sdx", type="disk", serial=self.serial)])]))
        if command[0] == "mount":
            if command[-1] == self.broken:
                raise live.Failed("mount: it is broken")
            self.mounted.append(command[-1])
        if command[0] == "umount":
            self.mounted.clear()
        return ""

    def test_all_file_systems_or_none(self):
        self.broken = "/old/home"
        for _ in range(2):
            with self.assertRaises(live.Failed):
                live.mount_old()
            self.assertEqual(self.mounted, [])
        self.broken = None
        live.mount_old()
        self.assertEqual(self.mounted, ["/old", "/old/home", "/old/boot"])
        before = len(self.commands)
        live.mount_old()
        self.assertEqual(len(self.commands), before)
        # Somebody has taken one away.
        self.mounted.remove("/old/home")
        live.mount_old()
        self.assertEqual(self.mounted, ["/old", "/old/home", "/old/boot"])

    def test_an_unclean_journal_stops_the_copy(self):
        live.mount_old()
        mounts = [c for c in self.commands if c[0] == "mount"]
        self.assertEqual({c[c.index("-o") + 1] for c in mounts}, {"ro"})
        for c in mounts:
            self.assertIn(("blockdev", "--setro", c[-2]), self.commands[: self.commands.index(c)])

    def test_the_files_come_from_the_disk_that_is_erased(self):
        self.serial = "copy-of-it"
        with self.assertRaisesRegex(live.Failed, "not on the disk test1"):
            live.mount_old()
        self.assertEqual(self.mounted, [])

    def test_half_a_list_is_no_list(self):
        def lists():
            return {"first": [], "home": ["code"], "kept": BrokenList()}

        class BrokenList(list):
            def __iter__(self):
                raise OSError("no space")

        (self.folder / "program").mkdir()
        live.mount_old()
        with mock.patch.object(live, "lists", side_effect=lists) as looked, mock.patch.object(live.subprocess, "Popen", side_effect=AssertionError("it copies")):
            for _ in range(2):
                with self.assertRaises(OSError):
                    live.pack("first")
            self.assertEqual(looked.call_count, 2)

    def erase(self, install):
        """How the install ends, with what `install` does in place of the real one."""
        import install as stick

        with mock.patch.object(live, "ready_to_erase"), mock.patch.object(live, "chosen_disk", return_value={}), mock.patch.object(stick, "install", side_effect=install):
            with contextlib.suppress(Exception):
                live.erase("test1")
        return live.state(), live.decided()

    def test_a_tailnet_that_does_not_take_the_login(self):
        """Nothing is erased yet, so the old Linux comes back, with its tailnet as it was."""
        machine = json.loads((self.folder / "facts.json").read_text())
        for tailnet, said in ((True, "the tailnet does not take the login"), (False, None)):
            (self.folder / "facts.json").write_text(json.dumps(dict(machine, tailnet=tailnet)))
            live.state(phase="ready", got=False, step="")
            with mock.patch.multiple(live, wait_for_network=mock.DEFAULT, use_early=mock.DEFAULT, download=mock.DEFAULT, enough_memory=mock.DEFAULT,
                                     next_address=mock.Mock(return_value=""), tailnet_runs=mock.Mock(return_value=False)) as done:  # fmt: skip
                if said:
                    with self.assertRaisesRegex(live.Failed, said):
                        live.get()
                else:
                    live.get()
            self.assertEqual((live.state()["got"], done["download"].called), (not said, not said))

    def test_nothing_is_written_yet(self):
        # The disk is in use, or has changed. Then the old Linux is still there.
        def fails(*_, **__):
            raise live.Failed("the disk is in use")

        now, decided = self.erase(fails)
        self.assertEqual((now["phase"], now["error"], decided), ("ready", "the disk is in use", None))

    def test_a_kernel_with_a_problem_restarts_only_when_there_is_something_to_start(self):
        names = ("panic_on_oops", "softlockup_panic", "hardlockup_panic", "panic")
        for name in names:
            (self.folder / name).write_text("1")
        seen = []

        def install(*_, before_erase=lambda: None, begun=lambda device: None, **__):
            before_erase()
            seen.append([(self.folder / name).read_text() for name in names] + [live.state()["on_disk"]])
            begun("/dev/sdx")
            seen.append([(self.folder / name).read_text() for name in names] + [live.state()["on_disk"]])

        for firmware in ("bios", "uefi"):
            with self.subTest(firmware=firmware):
                self.new_disk(firmware)
                now, decided = self.erase(install)
                self.assertEqual((seen, now["phase"], decided), ([["0"] * 4 + [False], ["1", "1", "1", "10", True]], "done", "erase"))
                seen.clear()
                # What starts it comes last, when the rest of it is on the disk.
                root, names_ = self.folder / "disk", [c[0] for c in self.commands]
                loader = names_.index("grub-install" if firmware == "bios" else "bootctl")
                self.assertIn(("sync", "-f", str(root)), self.commands[:loader])
                self.assertEqual((root / ".agos-remote/identity/ssh_host_ed25519_key").read_text(), "key")
                start = (root / "boot/agos-remote/grub/grub.cfg" if firmware == "bios" else root / "boot/loader/entries/nixos-agos-installer.conf").read_text()
                self.assertIn("agos.recovery", start)
                self.assertIn(f"agos.state={live.hashlib.sha256(b'state').hexdigest()} ", start)

    def test_a_disk_with_the_installer_is_not_erased_again(self):
        """It is the way back. Until it is there, a second try is the only way out of an empty disk."""
        erased = []

        def install(*_, before_erase=lambda: None, begun=lambda device: None, **__):
            before_erase()
            erased.append(live.state()["on_disk"])
            if fails == "early":
                raise live.Failed("the disk said no")
            begun("/dev/sdx")
            raise live.Failed("no space")

        for fails, tries in (("early", 2), ("late", 1)):
            with self.subTest(fails=fails):
                self.new_disk("bios")
                erased.clear()
                now, decided = self.erase(install)
                self.assertEqual((len(erased), now["phase"], now["on_disk"], decided), (tries, "failed", fails == "late", "erase"))

    def test_grub_gets_the_disk_when_its_menu_has_the_way_back(self):
        for firmware in ("bios", "uefi"):
            with self.subTest(firmware=firmware):
                root, order = self.new_disk(firmware), []
                with mock.patch.object(live, "run", side_effect=lambda *words, **_: order.append(" ".join(words[:2]))), \
                        mock.patch.object(live, "way_back", side_effect=lambda *_: order.append("way back")):  # fmt: skip
                    live.boot_agos(str(root), live.facts())
                self.assertEqual([step for step in order if not step.startswith("sync")], ["agos-install-system --menu", "way back", "agos-install-system --start"])

    def new_disk(self, firmware):
        import install as stick

        root = self.folder / "disk"
        shutil.rmtree(root, ignore_errors=True)
        for folder in ("adopted", "booted", "disk/boot/loader/entries", "disk/boot/agos-remote/grub", "disk/boot/grub", "disk/.agos-remote"):
            (self.folder / folder).mkdir(parents=True, exist_ok=True)
        for name, text in (("state.tar", "state"), ("store.squashfs", "store"), ("adopted/ssh_host_ed25519_key", "key"), ("booted/kernel", "k"), ("booted/initrd", "i")):
            (self.folder / name).write_text(text)
        (self.folder / "facts.json").write_text(json.dumps(dict(ready(), id="1", client_id="", firmware=firmware)))
        for patch in (mock.patch.object(stick, "ROOT", str(root)), mock.patch.object(live, "BOOTED", str(self.folder / "booted"), create=True),
                      mock.patch.object(stick, "boot_from_disk_next")):  # fmt: skip
            patch.start()
            self.addCleanup(patch.stop)
        return root

    def test_the_first_starts_of_agos_wait_for_nobody(self):
        """A panic, a hang or a question on the screen must become the next start. Later, the config decides."""
        words = "panic=10 boot.panic_on_fail systemd.watchdog_sec=60"
        for firmware in ("bios", "uefi"):
            with self.subTest(firmware=firmware):
                boot = self.new_disk(firmware) / "boot"
                if firmware == "bios":
                    starts = boot / "grub/grub.cfg"
                    # As on a real disk: the entry that starts by itself has the profile, and only the older ones have the store.
                    before = "".join(f"menuentry x {{\n  linux ($drive1)//kernels/a init={init}/init loglevel=4\n}}\n" for init in ("/nix/var/nix/profiles/system", "/nix/store/a"))
                else:
                    starts, before = boot / "loader/entries/nixos-a+3.conf", "title agOS\noptions init=/nix/store/a/init loglevel=4\nsort-key nixos\n"
                starts.write_text(before)
                live.way_back(str(boot.parent), live.facts())
                starts = starts if firmware == "bios" else boot / "loader/entries/nixos-a+2.conf"
                self.assertEqual(starts.read_text().count(f"loglevel=4 {words}\n"), before.count("loglevel=4"))
                script = (HERE / "over_ssh/confirm.sh").read_text().partition("\nseen=''")[0]
                for old, new in (("/.agos-remote", str(boot.parent / ".agos-remote")), ("/boot", str(boot))):
                    script = script.replace(f"={old}", f"={new}").replace(f" {old}", f" {new}")
                done = REAL_RUN(["bash", "-ec", f"sync() {{ :; }}\n{script}\nfinish"], capture_output=True, text=True)
                self.assertEqual((done.returncode, done.stderr), (0, ""))
                self.assertEqual(starts.read_text().strip(), before.strip())

    def test_the_servers_travel_with_what_says_that_they_are_complete(self):
        """From the old Linux into the memory, and from there on the disk. Without its list of files, agOS would get a server
        again. And without a server, nothing may be there: a folder of root in ~ would stay there for ever."""
        for name in ("old", "memory", "disk", "nothing", "empty"):
            (self.folder / name / "home/agent").mkdir(parents=True)
        for path in ("home/agent/.local/bin/goat2", "var/lib/goat2/files-1", "var/lib/goat2/log"):
            (self.folder / "old" / path).parent.mkdir(parents=True, exist_ok=True)
            (self.folder / "old" / path).write_text(path)
        found = lambda place: sorted(str(p.relative_to(self.folder / place)) for p in (self.folder / place).rglob("*") if p.is_file())  # noqa: E731
        everywhere = lambda *command, **_: REAL_RUN(command, check=True)  # noqa: E731
        (self.folder / "early.sha256").write_text("")
        with mock.patch.multiple(live, run=everywhere, wait_for_network=mock.DEFAULT, download=mock.DEFAULT), mock.patch.object(live.os, "listdir", return_value=[]):
            for place, memory, disk in (("old", "memory", "disk"), ("nothing", "empty", "empty")):
                with mock.patch.object(live, "TOP", str(self.folder / place)):
                    live.early()
                for name in ("sha256", "nar"):
                    (self.folder / f"early.{name}").write_text("")
                with mock.patch.object(live, "TOP", str(self.folder / memory)), \
                        mock.patch.object(live, "run", lambda *command, **_: None if command[0] == "nix-store" else everywhere(*command)):  # fmt: skip
                    live.use_early()
                    live.put_servers(str(self.folder / disk))
        self.assertEqual(found("memory"), found("old"))
        self.assertEqual(found("disk"), ["home/agent/.local/bin/goat2", "var/lib/goat2/files-1", "var/lib/goat2/log"])
        self.assertEqual([p.name for p in (self.folder / "empty/home/agent").iterdir()], [])

    def downloads(self, *names, fails=()):
        """What download() asks nix-store for, one list for each process. A name in `fails` breaks that many times."""
        system, asked, left = self.folder / "system", [], dict(fails)
        recipe = self.folder / "claude.drv"
        recipe.write_text("")
        (system / "agos/downloads").mkdir(parents=True, exist_ok=True)
        if not (system / "agos/downloads/1-claude").exists():
            (system / "agos/downloads/1-claude").symlink_to(recipe)
        # Each side waits for the other one, so this works only when the server does not wait for the packages.
        both = threading.Barrier(2, timeout=10)

        def run(*command, input=None):
            if command[0] == "agos-evaluate":
                return json.dumps(dict(machines=[dict(services=[dict(name="goat2")])]))
            if command[0].endswith("/agos/compose"):
                return "\n".join(f"/nix/store/{n}" for n in names)
            self.assertEqual(command, ("xargs", "nix-store", "--realise"))
            asked.append([Path(path).name for path in input.split()])
            if len(asked) == 1:
                both.wait()
            for name in asked[-1]:
                if left.get(name):
                    left[name] -= 1
                    raise live.Failed(f"no {name}")
            return ""

        with mock.patch.multiple(live, run=run, base=lambda: str(system), server_folder=mock.DEFAULT, get_server=lambda *_: both.wait()), \
                mock.patch.object(live.plan, "wrong_config", return_value=[]):  # fmt: skip
            try:
                live.download()
            except live.Failed as error:
                asked.append(str(error))
        return asked

    def test_a_recipe_never_runs_beside_a_copy_from_the_cache(self):
        """Nix can wait forever when one process does both."""
        self.assertEqual(self.downloads("1-git", "1-claude", "1-jq"), [["1-git", "1-jq"], ["claude.drv"]])
        self.assertEqual(self.downloads("1-git"), [["1-git"]])
        self.assertEqual(self.downloads("1-claude"), [["claude.drv"]])
        # Each has its own tries, and without the copies there is no recipe.
        self.assertEqual(self.downloads("1-git", "1-claude", fails={"1-git": 1, "claude.drv": 2}), [["1-git"]] * 2 + [["claude.drv"]] * 3)
        self.assertEqual(self.downloads("1-git", "1-claude", fails={"1-git": 3}), [["1-git"]] * 3 + ["no 1-git"])

    def test_a_server_leaves_only_the_list_of_its_files(self):
        def run(*command, **_):
            folder = Path(next(word for word in command if word.startswith("STATE_DIRECTORY=")).partition("=")[2])
            for name in ("files-1", "log", "agos-state"):
                (folder / name).write_text(name)

        with mock.patch.multiple(live, run=run, TOP=str(self.folder)), mock.patch.object(live.os, "chown"):
            live.get_server("/system", "goat2", live.server_folder("goat2"))
        self.assertEqual(os.listdir(self.folder / "var/lib/goat2"), ["files-1"])

    def test_agent_gets_into_the_folder_of_its_server(self):
        """The old Linux has no /var/lib in the folder that looks like the installer, and this program makes its files for root only."""
        before = os.umask(0o077)
        self.addCleanup(os.umask, before)
        with mock.patch.object(live, "TOP", str(self.folder)), mock.patch.object(live.os, "chown") as chown:
            folder = live.server_folder("goat2")
        self.assertEqual(folder, f"{self.folder}/var/lib/goat2")
        chown.assert_called_once_with(folder, *live.AGENT)
        for path in ("var", "var/lib"):
            self.assertEqual((self.folder / path).stat().st_mode & 0o777, 0o755, path)

    def test_it_says_that_it_leaves_for_agos(self):
        """Until the restart it still answers. Who asks then must not read that the installer is back."""
        starts = self.new_disk("bios") / "boot/grub/agos-starts"
        starts.write_text("agos_starts=0")
        live.state(phase="recovery", used=True)
        found = dict(blockdevices=[dict(path="/dev/sdx2", label="agos-boot"), dict(path="/dev/sdx3", label="agos-root")])
        places = {"/dev/sdx2": starts.parent.parent, "/dev/sdx3": starts.parent.parent.parent}
        with mock.patch.object(live, "leave_old"), mock.patch.object(live, "chosen_disk", return_value=dict(path="/dev/sdx")), \
                mock.patch.object(live, "mounted", lambda device: contextlib.nullcontext(str(places[device]))), \
                mock.patch.object(live, "run", side_effect=lambda *words, **_: self.commands.append(words) or json.dumps(found)):  # fmt: skip
            live.start_agos()
        self.assertIn(("grub-editenv", str(starts), "set", "agos_starts=ok"), self.commands)
        self.assertIn("reboot", self.commands[-1])
        self.assertEqual(live.state()["phase"], "done")

    def test_somebody_can_log_in_when_the_new_disk_cannot_be_read(self):
        (self.folder / "ssh").mkdir()
        (self.folder / "cmdline").write_text("agos.recovery agos.root=u-new agos.fs=xfs")
        self.new_disk("bios")
        (self.folder / "adopted/ssh_host_ed25519_key.pub").write_text("public")
        self.broken = "/old"
        copied, real = [], open
        there = lambda path, *how, **more: real(str(self.folder / "cmdline") if path == "/proc/cmdline" else path if str(path).startswith(str(self.folder)) else os.devnull, *how, **more)  # noqa: E731
        with mock.patch.object(live, "RECOVERY", True), mock.patch.object(live, "open", there, create=True), mock.patch.object(live, "write_network"), \
                mock.patch.object(live.shutil, "copy2", side_effect=lambda a, b: copied.append(b)):  # fmt: skip
            live.adopt()
        self.assertIn("/etc/ssh/ssh_host_ed25519_key", copied)
        now = live.state()
        self.assertEqual((now["phase"], now["used"]), ("recovery", True))

    def test_the_next_try_gets_new_downloads_only_for_a_new_config(self):
        for text, got in (("same", True), ("other", False)):
            for folder in ("config", "program", "new/config", "new/program"):
                (self.folder / folder).mkdir(parents=True, exist_ok=True)
            (self.folder / "config/a").write_text("same")
            (self.folder / "new/config/a").write_text(text)
            (self.folder / "new/program/live.py").write_text("new")
            (self.folder / "new/state.tar").write_text("new state")
            live.state(phase="failed", got=True)
            with mock.patch.object(live.subprocess, "run", REAL_RUN):
                live.renew()
            self.assertEqual(live.state()["got"], got)
            self.assertEqual((self.folder / "config/a").read_text(), text)
            self.assertEqual((self.folder / "program/live.py").read_text(), "new")
            self.assertEqual((self.folder / "state.tar").read_text(), "new state")
        live.state(phase="erasing")
        with self.assertRaises(live.Failed):
            live.renew()

    def test_a_failed_install_can_be_tried_again(self):
        import install as stick

        uses = [True]
        live.state(phase="failed", got=True, archives=dict(first=dict(in_memory=True)))
        with mock.patch.object(stick, "unmount", side_effect=uses.clear), mock.patch.object(live, "chosen_disk"), \
                mock.patch.object(stick, "look_once_more", side_effect=lambda *_: uses and self.fail("in use at /mnt/agos/boot")), \
                mock.patch.object(live, "enough_memory"):  # fmt: skip
            live.ready_to_erase("test1")

    def test_the_names_of_files_that_were_there(self):
        line = "tar: code/a b: skipping existing file\ntar: .config: skipping existing file\n"
        home, root = self.folder / "home", self.folder / "root"
        (home / ".config").mkdir(parents=True)
        (root / "var/lib/agos").mkdir(parents=True)
        with mock.patch.object(live.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", line)):
            live.extract("first", str(home), str(root))
        self.assertEqual((root / "var/lib/agos/not-put-back").read_text(), "code/a b\n")


class Scripts(unittest.TestCase):
    """The scripts that run without this computer."""

    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        (self.folder / "bin").mkdir()

    def program(self, name, text):
        path = self.folder / "bin" / name
        path.write_text(f"#!/bin/sh\n{text}\n")
        path.chmod(0o755)

    def bash(self, script, *changes, **more):
        for old, new in changes:
            self.assertIn(old, script)
            script = script.replace(old, new)
        environment = dict(os.environ, PATH=f"{self.folder}/bin:{os.environ['PATH']}")
        return subprocess.run(["bash", "-e", "-c", script], env=environment, capture_output=True, text=True, timeout=30, **more)

    def test_grub_never_waits_for_a_person(self):
        text = (HERE / "over_ssh/start.sh").read_text()
        entry = text.partition("--id agos-remote {\n")[2].partition("\n}\n")[0].replace("$(findmnt -no UUID -T /boot)", "id")
        # The language of GRUB is this part of the one of the shell.
        for fails, last in (("linux", "reboot"), ("initrd", "reboot"), ("boot", "reboot"), ("", "boot")):
            words = "".join(f"{w}() {{ echo {w}; {'exit' if w == 'reboot' or w == 'boot' and fails != w else 'return'} {int(w == fails)}; }}\n"
                            for w in ("search", "linux", "initrd", "boot", "reboot"))  # fmt: skip
            done = subprocess.run(["bash", "-c", f"{words}{entry}\nwait", "x", *"1234567"], capture_output=True, text=True)
            self.assertEqual(done.stdout.split()[-1:], [last], f"{fails}: {done.stdout}{done.stderr}")

    def test_a_menu_with_an_error_changes_nothing(self):
        root = self.folder
        (root / "grub").mkdir()
        menu = root / "grub/custom.cfg"
        for name, text in (("findmnt", "echo id"), ("grub-mkrelpath", "echo /agos-remote"), ("sha256sum", "cat >/dev/null"), ("sync", ":"), ("systemctl", ":"), ("systemd-run", ":"),
                           ("grub-reboot", ":"), ("grub-editenv", "echo next_entry=agos-remote")):  # fmt: skip
            self.program(name, text)
        script = "set -- 1 2 3 4 id ext4 words\n" + (HERE / "over_ssh/start.sh").read_text()
        for before in (None, "# agOS\nthe last one\n"):
            for works in (False, True):
                with self.subTest(before=before, works=works):
                    menu.unlink(missing_ok=True) if before is None else menu.write_text(before)
                    self.program("grub-script-check", f"grep -q menuentry $1 && exit {int(not works)}")
                    done = self.bash(script, ("/boot/grub/", f"{root}/grub/"))
                    self.assertEqual(done.returncode == 0, works, done.stderr)
                    now = menu.read_text() if menu.exists() else None
                    self.assertIn("menuentry", now) if works else self.assertEqual(now, before)

    def confirm(self, up, check=0, route=True, tailnet=None, login=(), firmware="bios"):
        """One start of agOS. Gives the files that it leaves, and whether it restarts."""
        root = self.folder
        for folder in ("way", "boot/grub", "boot/loader/entries", "ssh"):
            (root / folder).mkdir(parents=True, exist_ok=True)
        (root / "ssh/agent").write_text("key")
        (root / "uptime").write_text(f"{up}.5 1.0\n")
        (root / "restarted").unlink(missing_ok=True)
        if tailnet is not None:
            (root / "way/tailnet").touch()
        self.program("ip", self.ip("echo default via here" if route else ":"))
        # Its client comes with a package of the config, so it can be missing.
        self.program("tailscale", "exit 127")
        self.program("curl", f"echo '{json.dumps(dict(BackendState='Running' if tailnet else 'Starting'))}'")
        self.program("jq", 'grep -oE "Running|Starting"')
        self.program("agos-check", f"exit {check}")
        self.program("journalctl", self.logins(login))
        self.program("systemctl", f"touch {root}/restarted")
        self.program("grub-editenv", 'echo "$3" >"$1"')
        self.program("sync", ":")
        self.program("sleep", f"echo 300.0 1.0 >{root}/uptime")
        server = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(server.close)

        def banner():
            with contextlib.suppress(OSError):
                while True:
                    with server.accept()[0] as connection:
                        connection.sendall(b"SSH-2.0-test\r\n")

        threading.Thread(target=banner, daemon=True).start()
        script = "\n".join((HERE / f"over_ssh/{name}").read_text() for name in ("reach.sh", "confirm.sh"))
        done = self.bash(script, ("/proc/uptime", f"{root}/uptime"), ("/.agos-remote", f"{root}/way"), ("/boot", f"{root}/boot"),
                         ("127.0.0.1/22", f"127.0.0.1/{server.getsockname()[1]}"), ("/etc/ssh/authorized_keys.d", f"{root}/ssh"),
                         ("/run/agos-confirm.log", f"{root}/log"), ("/run/agos-reached", f"{root}/reached"))  # fmt: skip
        return (root / "restarted").exists(), done.stdout + done.stderr

    def ip(self, route):
        return f"case $* in *addr*) echo '2: eth0    inet 192.0.2.5/24 brd 192.0.2.255 scope global eth0'; echo '2: eth0    inet6 2001:db8::5/64 scope global' ;; *) {route} ;; esac"

    def logins(self, addresses):
        return "\n".join(f"echo Accepted publickey for agent from {a} port 4000 ssh2" for a in addresses) or ":"

    # agos-guard tries a login from a network of its own, and an agent can log in on its own machine. Nobody came in.
    NOT_FROM_OUTSIDE = ("198.51.100.2", "2001:db8:a905::2", "192.0.2.5", "2001:db8::5", "127.0.0.1", "::1")

    def left(self):
        starts = self.folder / "boot/grub/agos-starts"
        return starts.read_text().strip() if starts.exists() else None, sorted(p.name for p in (self.folder / "boot/loader/entries").iterdir())

    def new_boot(self):
        for folder in ("way", "boot"):
            shutil.rmtree(self.folder / folder, ignore_errors=True)
        (self.folder / "boot/grub").mkdir(parents=True)
        (self.folder / "boot/loader/entries").mkdir(parents=True)
        (self.folder / "way").mkdir()
        (self.folder / "boot/grub/agos-starts").write_text("agos_starts=1\n")
        for name in ("nixos-a+1-1.conf", "nixos-agos-installer.conf"):
            (self.folder / "boot/loader/entries" / name).touch()

    def test_an_agos_that_works_takes_the_installer_away(self):
        self.new_boot()
        self.assertFalse(self.confirm(20)[0])
        self.assertFalse((self.folder / "way").exists())
        self.assertNotIn("nixos-agos-installer.conf", self.left()[1])

    def test_short_starts_do_not_bring_the_installer(self):
        self.new_boot()
        # The power goes away while agos-check runs. By then, the boot loader counts no more.
        with mock.patch.object(self, "program", side_effect=lambda name, text, real=self.program: real(name, "kill -9 $PPID" if name == "agos-check" else text)):
            self.confirm(20)
        self.assertEqual(self.left(), ("agos_starts=ok", ["nixos-a.conf", "nixos-agos-installer.conf"]))
        self.assertTrue((self.folder / "way/reached").exists())
        # One bad check, for days.
        self.assertFalse(self.confirm(20, check=1)[0])
        self.assertEqual(self.left()[0], "agos_starts=ok")

    def test_nobody_reaches_it_any_more(self):
        self.new_boot()
        self.confirm(20, check=1)
        # Once is a cable, or a router that restarts.
        self.assertTrue(self.confirm(20, route=False)[0])
        self.assertEqual(self.left()[0], "agos_starts=ok")
        self.confirm(20, check=1)
        self.assertTrue(self.confirm(20, route=False)[0])
        self.assertEqual(self.left()[0], "agos_starts=ok")
        self.assertTrue(self.confirm(20, route=False)[0])
        self.assertEqual(self.left(), ("agos_starts=0", ["nixos-a+0-2.conf", "nixos-agos-installer.conf"]))
        self.assertTrue((self.folder / "way/reached").exists())

    def test_nobody_has_ever_reached_it(self):
        self.new_boot()
        self.assertTrue(self.confirm(20, route=False)[0])
        # The boot loader goes on with its count.
        self.assertEqual(self.left(), ("agos_starts=1", ["nixos-a+1-1.conf", "nixos-agos-installer.conf"]))
        self.assertFalse((self.folder / "way/reached").exists())

    def test_somebody_who_logs_in_reaches_it(self):
        self.new_boot()
        restarts, said = self.confirm(20, tailnet=False, login=["192.0.2.9"])
        self.assertFalse(restarts, said)
        self.assertIn("Tailscale is not signed in", said)
        # Not all is well, so the way back stays.
        self.assertTrue((self.folder / "way/reached").exists())
        self.assertTrue(self.confirm(20, tailnet=False)[0])

    def test_it_needs_no_program_of_the_config_to_see_its_tailnet(self):
        self.new_boot()
        restarts, said = self.confirm(20, tailnet=True)
        self.assertFalse(restarts, said)
        self.assertFalse((self.folder / "way").exists(), said)

    def test_a_login_of_the_machine_itself_reaches_nothing(self):
        self.new_boot()
        self.assertTrue(self.confirm(20, route=False, login=self.NOT_FROM_OUTSIDE)[0])
        self.assertFalse((self.folder / "way/reached").exists())

    def way_in(self, route=True, server=True, open_login=(), last_login=(), reached=True, back_after=None, done_after=None):
        """15 minutes of an agOS that is not confirmed. After how many seconds it restarts, or None."""
        root = self.folder
        for folder in ("way", "ssh"):
            (root / folder).mkdir(exist_ok=True)
        (root / "ssh/agent").write_text("key")
        (root / "uptime").write_text("1000.5 1.0\n")
        (root / "reached").touch() if reached else (root / "reached").unlink(missing_ok=True)
        (root / "restarted").unlink(missing_ok=True)
        now = f"read -r up _ <{root}/uptime; up=${{up%.*}}"
        self.program("ip", self.ip("echo default via here" if route else f"{now}; [ $up -ge {1000 + back_after if back_after else 99999} ] && echo default via here"))
        self.program("ss", "\n".join(f"echo '0 0 192.0.2.5:22 {f'[{a}]' if ':' in a else a}:4000 '" for a in open_login) or ":")
        self.program("journalctl", self.logins(last_login))
        self.program("systemctl", f"cp {root}/uptime {root}/restarted")
        # Then the installer is gone.
        self.program("sleep", f"{now}; echo $((up + $1)).0 1.0 >{root}/uptime; [ $up -lt {1000 + (done_after or 900)} ] || rm -r {root}/way")
        self.program("timeout", 'echo "SSH-"' if server else "exit 1")
        script = "\n".join((HERE / f"over_ssh/{name}").read_text() for name in ("reach.sh", "way-in.sh"))
        done = self.bash(script, ("/proc/uptime", f"{root}/uptime"), ("/.agos-remote", f"{root}/way"), ("/etc/ssh/authorized_keys.d", f"{root}/ssh"), ("/run/agos-reached", f"{root}/reached"))
        self.assertEqual((done.returncode, done.stderr), (0, ""))
        return float((root / "restarted").read_text().split()[0]) - 1000 if (root / "restarted").exists() else None

    def test_the_way_in_breaks_while_agos_runs(self):
        self.assertIsNone(self.way_in())
        for broken in (dict(route=False), dict(server=False)):
            with self.subTest(**broken):
                after = self.way_in(**broken)
                self.assertTrue(after and 300 <= after <= 320, after)
                # Somebody is there, or was a moment ago.
                self.assertIsNone(self.way_in(**broken, open_login=["192.0.2.9"]))
                self.assertIsNone(self.way_in(**broken, open_login=["2001:db8::9"]))
                self.assertIsNone(self.way_in(**broken, last_login=["192.0.2.9"]))
                # Nobody has reached this start yet, so confirm.sh counts it.
                self.assertIsNone(self.way_in(**broken, reached=False))
                # It has confirmed itself in the meantime.
                self.assertIsNone(self.way_in(**broken, done_after=200))
        # A router that restarts.
        self.assertIsNone(self.way_in(route=False, back_after=200))

    def test_a_login_of_the_machine_itself_is_no_way_in(self):
        self.assertTrue(self.way_in(route=False, open_login=self.NOT_FROM_OUTSIDE))
        self.assertTrue(self.way_in(route=False, last_login=self.NOT_FROM_OUTSIDE))

    def test_two_names_of_one_old_file(self):
        home, new = self.folder / "home", self.folder / "source"
        home.mkdir()
        new.mkdir()
        (new / "one").write_text("old")
        os.link(new / "one", new / "two")
        (new / "three").write_text("three")
        (home / "one").write_text("new")
        (home / "two").write_text("new")
        archive = subprocess.run(["tar", "-c", "--zstd", "-C", new, "."], capture_output=True, check=True).stdout
        script = (HERE / "over_ssh/put-back.sh").read_text()
        for old, there in (("/var/lib/agos", str(self.folder)), ("/home/.agos-files", f"{self.folder}/files"), ("/home/agent", str(home))):
            script = script.replace(old, there)
        done = subprocess.run(["bash", "-c", script], input=archive, capture_output=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((self.folder / "not-put-back").read_text().split(), ["one", "two"])
        self.assertEqual((home / "three").read_text(), "three")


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
            ".claude.json": "first", ".bashrc": "first", ".local/bin/claude": "again", ".local/bin/mine": "home", ".config/systemd/user/goat2-host.service": "again",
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


class Parts(unittest.TestCase):
    """The parts of the VM test may run on several machines. Together they count only for the same code and image."""

    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)

    def note(self, host, name, ok=True, code="c1", image="i1"):
        with mock.patch("socket.gethostname", return_value=host):
            parts.note(self.folder, code, image, name, ok)

    def test_two_machines_count_together(self):
        self.note("a", "hang")
        self.note("b", "killed")
        self.assertEqual(parts.passed(self.folder, "c1", "i1"), {"hang", "killed"})

    def test_other_code_or_another_image_does_not_count(self):
        self.note("a", "hang", code="c2")
        self.note("b", "killed", image="i2")
        self.assertEqual(parts.passed(self.folder, "c1", "i1"), set())

    def test_one_failure_counts_also_when_the_part_passes_elsewhere(self):
        self.note("a", "hang", ok=False)
        self.note("a", "hang")
        self.note("b", "hang")
        self.assertEqual(parts.passed(self.folder, "c1", "i1"), set())

    def test_a_line_that_was_cut_off_does_not_count(self):
        self.note("a", "killed")
        (self.folder / "parts-b").write_text("ok c1 i1 hang")
        self.assertEqual(parts.passed(self.folder, "c1", "i1"), {"killed"})


if __name__ == "__main__":
    unittest.main()
