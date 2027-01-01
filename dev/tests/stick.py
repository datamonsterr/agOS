"""Installs virtual machines from the real image, on a USB stick that QEMU makes. It uses the page as a
person does: with the keyboard, and by reading the screen. "dev/stick test" runs it.

    first    UEFI, an empty disk, all answers by keyboard. It restarts by itself, with the stick still in
    again    the same machine, started from the stick once more: nothing is erased
    second   BIOS, an empty disk, no input at all
    data     UEFI, a disk with files: one key

The parts use one stick, so the others need the first one. When it fails, they do not run. Pictures of all screens are in .agos/screens/,
and the results for dev/goals in .agos/vm-stick-PART."""

import base64
import contextlib
import hashlib
import json
import os
import pathlib
import re
import shutil
import socket
import subprocess
import sys
import time
import zoneinfo

IMAGE = pathlib.Path(sys.argv[1])
SHARED = pathlib.Path("/agos")
# Not in .agos/: dev/remote would copy the disks back.
WORK = pathlib.Path(os.environ.get("AGOS_IMAGES") or (SHARED if SHARED.is_dir() else pathlib.Path("/tmp"))) / f"agos-stick-test-{pathlib.Path.cwd().name}"
SCREENS = pathlib.Path(".agos/screens")
FIRMWARE = os.environ["AGOS_OVMF"]
STICK = WORK / "stick.img"
KEY = WORK / "key"
MEMORY = 3400
BUNDLE = json.loads(pathlib.Path("installer/bundle.json").read_text())
PRESETS = json.loads(pathlib.Path("installer/presets.json").read_text())
START = {start["id"]: start["items"] for start in PRESETS["start"]}
# "ssh" installs almost nothing, for a quick look. The default is what an owner gets.
CHOICE = os.environ.get("AGOS_BUNDLE", "default")
broken = set()
results = []

# The image has nothing for this test. systemd takes units from the firmware of a virtual machine: one says
# on the serial port what the installer does, and one gives a console for a look after a failure.
UNITS = {
    "systemd.extra-unit.test-log.service": "[Unit]\nAfter=agos-installer.service\n[Service]\nRestart=always\n"
    "ExecStart=/bin/sh -c 'exec /run/current-system/sw/bin/journalctl -b -f -n all -o cat -u agos-installer >/dev/ttyS0'\n",
    "systemd.extra-unit.test-console.service": "[Unit]\nAfter=agos-installer.service\n[Service]\nRestart=always\n"
    "ExecStart=/bin/sh -l\nStandardInput=tty-force\nStandardOutput=tty\nTTYPath=/dev/ttyS1\n"
    # A shell that waits for a person does not end when it is asked to.
    "KillSignal=SIGHUP\nTimeoutStopSec=1\n",
    "systemd.unit-dropin.multi-user.target": "[Unit]\nWants=test-log.service test-console.service\n",
}
# As the page writes them, such as "America/New York".
ZONES = {zone.replace("_", " ") for zone in zoneinfo.available_timezones() if "/" in zone and not zone.startswith("Etc/")}
KEYS = {" ": "spc", "-": "minus", "/": "slash", ".": "dot", "+": "shift-equal", "=": "equal", "@": "shift-2", "_": "shift-minus", ":": "shift-semicolon"}


def read(picture):
    """What a person can read on it. Each way to look for lines misses others, for example in a field."""
    ways = [
        subprocess.run(["tesseract", picture, "-", "--psm", way], capture_output=True, text=True, check=True, env={**os.environ, "OMP_THREAD_LIMIT": "1"})
        for way in ("11", "6", "3")
    ]
    return [" ".join(way.stdout.split()) for way in ways]


def plain(text):
    """Without the differences that are hard to see on a picture: "ext4" is often read as "extd"."""
    return re.sub(r"[^a-z0-9]", "", text.lower().translate(str.maketrans("01|i4", "ollld")))


class Vm:
    def __init__(self, name, firmware, stick_first=False, stick=True, port=2222, screen=(1024, 768), other=None):
        self.name, self.port, self.number = name, port, 0
        self.console = WORK / f"{name}.log"
        self.console.unlink(missing_ok=True)
        for old in ("qmp", "shell"):
            (WORK / f"{name}.{old}").unlink(missing_ok=True)
        disk = WORK / f"{name}.qcow2"
        # vmport=off: with it, Linux takes the mouse of VMware, and that one does not hear mouse().
        command = [
            "qemu-system-x86_64", "-name", name, "-machine", "q35,accel=kvm,vmport=off", "-cpu", "host", "-smp", "4", "-m", str(MEMORY),
            "-display", "none", "-vga", "std", "-global", f"VGA.xres={screen[0]}", "-global", f"VGA.yres={screen[1]}",
            "-qmp", f"unix:{WORK}/{name}.qmp,server,nowait",
            "-serial", f"file:{self.console}", "-serial", f"unix:{WORK}/{name}.shell,server,nowait",
            "-netdev", f"user,id=net,net=192.0.2.0/24,hostfwd=tcp:127.0.0.1:{port}-:22", "-device", "virtio-net-pci,netdev=net,romfile=",
            "-drive", f"file={disk},if=none,id=disk,discard=unmap,cache=unsafe",
            "-device", "ahci,id=sata", "-device", f"ide-hd,bus=sata.0,drive=disk,id=disk0,serial=TEST-{name},model=Test disk" + ("" if firmware == "uefi" else ",bootindex=" + ("2" if stick_first else "1")),
            "-device", "qemu-xhci,id=usb", "-device", "usb-kbd,bus=usb.0",
        ]  # fmt: skip
        if stick:
            # A stick, and not a CD: the firmware and Linux take other ways to it.
            order = ",bootindex=1" if stick_first else "" if firmware == "uefi" else ",bootindex=2"
            command += ["-drive", f"file={STICK},if=none,id=stick,format=raw,cache=writethrough", "-device", f"usb-storage,bus=usb.0,drive=stick,id=stick,removable=on{order}"]
        if other:
            command += ["-drive", f"file={other},if=none,id=other,format=raw,cache=unsafe", "-device", "ide-hd,bus=sata.1,drive=other,serial=TEST-other,model=Old disk"]
        if firmware == "uefi":
            settings = WORK / f"{name}.fd"
            if not settings.exists():
                shutil.copyfile(f"{FIRMWARE}/OVMF_VARS.fd", settings)
            command += ["-drive", f"if=pflash,format=raw,readonly=on,file={FIRMWARE}/OVMF_CODE.fd", "-drive", f"if=pflash,format=raw,file={settings}"]
        for unit, text in UNITS.items():
            (WORK / unit).write_text(f"io.systemd.credential.binary:{unit}={base64.b64encode(text.encode()).decode()}")
            command += ["-smbios", f"type=11,path={WORK / unit}"]
        self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL)
        self.qmp = self.connect(f"{WORK}/{name}.qmp")
        self.replies = self.qmp.makefile("r")
        self.replies.readline()
        self.ask("qmp_capabilities")

    def connect(self, path):
        for _ in range(100):
            with contextlib.suppress(OSError):
                link = socket.socket(socket.AF_UNIX)
                link.connect(path)
                return link
            time.sleep(0.1)
        raise AssertionError(f"QEMU did not start: {self.process.poll()}")

    def ask(self, command, **arguments):
        self.qmp.sendall(json.dumps({"execute": command, "arguments": arguments}).encode() + b"\n")
        while True:
            reply = json.loads(self.replies.readline())
            if "error" in reply:
                raise AssertionError(f"{command}: {reply['error']['desc']}")
            if "return" in reply:
                return reply["return"]

    def key(self, *names, times=1):
        for _ in range(times):
            for name in names:
                self.ask("send-key", keys=[{"type": "qcode", "data": part} for part in name.split("-")], **{"hold-time": 20})
                time.sleep(0.06)

    def type(self, text):
        for letter in text:
            self.key(f"shift-{letter.lower()}" if letter.isupper() else KEYS.get(letter, letter))

    def mouse(self, right, down):
        self.ask("input-send-event", events=[{"type": "rel", "data": {"axis": axis, "value": way}} for axis, way in (("x", right), ("y", down))])

    def pixels(self):
        file = WORK / f"{self.name}.ppm"
        self.ask("screendump", filename=str(file), format="ppm")
        return file.read_bytes()

    def look(self, what):
        file = SCREENS.resolve() / f"{self.name}-{self.number:02}-{what}.png"
        self.ask("screendump", filename=str(file), format="png")
        return file

    def picture(self, what, *texts, seconds=60, without=None, one_of=()):
        """Waits until all these texts and `one_of` them can be read on the screen, and `without` cannot, and keeps a
        picture."""
        self.number += 1
        end = time.monotonic() + seconds
        while True:
            time.sleep(0.5)
            # Reading takes seconds, and a boot menu does not wait for that. So the machine stands still.
            self.ask("stop")
            seen = read(self.look(what))
            self.ask("cont")
            missing = [text for text in texts if not any(plain(text) in plain(way) for way in seen)]
            if without and any(plain(without) in plain(way) for way in seen):
                missing.append(f"no {without}")
            if one_of and not any(plain(text) in plain(way) for text in one_of for way in seen):
                missing.append(f"one of {len(one_of)}, such as {min(one_of)}")
            if not missing:
                return
            assert self.process.poll() is None, "QEMU ended"
            assert "screen failed" not in self.log().splitlines(), "\n".join(self.log().splitlines()[-15:])
            assert time.monotonic() < end, f"{missing} is not on the screen after {seconds} s. There is only: {seen}"

    def slow_disk(self, bytes_a_second):
        self.ask("block_set_io_throttle", id="disk0", bps=0, bps_rd=bytes_a_second, bps_wr=0, iops=0, iops_rd=0, iops_wr=0)

    def slow_stick_when_linux_starts(self):
        """Names such as by-label/AGOS-INSTALL then mean the whole stick, before they mean its partition."""
        before, since = 0, time.monotonic()
        # The boot loader has read Linux when it is quiet, and Linux comes to the stick 2 s later.
        while before < 30 << 20 or time.monotonic() - since < 0.5:
            time.sleep(0.02)
            now = next(b["stats"]["rd_bytes"] for b in self.ask("query-blockstats") if b.get("device") == "stick")
            if now != before:
                before, since = now, time.monotonic()
        for reads, seconds in ((8, 12), (0, 0)):
            self.ask("block_set_io_throttle", device="stick", bps=0, bps_rd=0, bps_wr=0, iops=0, iops_rd=reads, iops_wr=0)
            time.sleep(seconds)

    def log(self):
        return self.console.read_text(errors="replace") if self.console.exists() else ""

    def wait_for(self, line, seconds, also=()):
        """A line of the installer's own log."""
        end = time.monotonic() + seconds
        while True:
            lines = self.log().splitlines()
            if line in lines:
                return
            for bad in also:
                assert bad not in lines, f"{bad}, and not {line}:\n" + "\n".join(lines[-25:])
            assert self.process.poll() is None, "QEMU ended"
            assert time.monotonic() < end, f"no {line!r} after {seconds} s:\n" + "\n".join(lines[-25:])
            time.sleep(0.5)

    def wait_until(self, ready, seconds):
        end = time.monotonic() + seconds
        while not ready():
            assert time.monotonic() < end, f"nothing after {seconds} s"
            time.sleep(0.2)

    def ssh(self, command, timeout=120):
        return subprocess.run(
            ["ssh", "-i", KEY, "-p", str(self.port), "-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "-o", "StrictHostKeyChecking=no",
             "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "agent@127.0.0.1", command],
            capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL,
        )  # fmt: skip

    def wait_for_ssh(self, seconds=150):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            with contextlib.suppress(subprocess.TimeoutExpired):
                if self.ssh("true", 10).returncode == 0:
                    return
            time.sleep(1)
        raise AssertionError(f"no login after {seconds} s: {self.ssh('true').stderr}")

    def switch_off(self):
        """As a person does. A power cut right after the first start would lose what a server has just written."""
        self.ssh("sudo systemctl poweroff")
        self.process.wait(90)

    def pull_out(self):
        self.ask("device_del", id="stick")

    def shell(self, command, seconds=20):
        """For a look at an installer that failed."""
        with contextlib.suppress(OSError):
            link = self.connect(f"{WORK}/{self.name}.shell")
            link.settimeout(seconds)
            link.sendall(f"\n{command}; echo END-$((1+1))\n".encode())
            text = b""
            with contextlib.suppress(TimeoutError):
                while b"END-2" not in text:
                    text += link.recv(65536)
            return text.decode(errors="replace")

    def stop(self):
        with contextlib.suppress(Exception):
            self.ask("quit")
        with contextlib.suppress(subprocess.TimeoutExpired):
            self.process.wait(10)
        self.process.kill()


@contextlib.contextmanager
def vm(name, *args, **kwargs):
    machine = Vm(name, *args, **kwargs)
    try:
        yield machine
    except BaseException:
        machine.number += 1
        machine.look("failed")
        print(machine.shell("journalctl -b --no-pager -o cat -n 60; lsblk -f; ls -l /dev/agos-install"))
        raise
    finally:
        machine.stop()


def remove_disk(name):
    for old in WORK.glob(f"{name}.*"):
        old.unlink()


def new_disk(name, size="24G"):
    remove_disk(name)
    subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", WORK / f"{name}.qcow2", size], check=True)


def disk_with_data(name):
    """Something of Windows, and a partition with files."""
    raw = WORK / f"{name}.raw"
    with raw.open("wb") as file:
        file.truncate(24 << 30)
    parts = "label: gpt\nsize=16MiB, type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE\ntype=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7\n"
    subprocess.run(["sfdisk", "-q", raw], input=parts, text=True, check=True)
    subprocess.run(["mkfs.ext4", "-q", "-F", "-L", "photos", "-E", f"offset={17 << 20}", raw, "1000000"], check=True)
    return raw


def fingerprint(file):
    """Of each block that is not empty, and its place. Not of the places that the file system calls data: these can
    change when somebody only reads the file."""
    found, at, end, empty = hashlib.sha256(), 0, file.stat().st_size, bytes(4096)
    with file.open("rb") as disk:
        while at < end:
            try:
                start = os.lseek(disk.fileno(), at, os.SEEK_DATA)
            except OSError:
                break  # the rest is empty
            at = os.lseek(disk.fileno(), start, os.SEEK_HOLE)
            disk.seek(start)
            for place in range(start, at, len(empty)):
                block = disk.read(len(empty))
                if block != empty:
                    found.update(b"%d " % place + block)
    return found.hexdigest()


def on_stick(*command):
    """mtools on the third partition of the stick."""
    start = int(json.loads(subprocess.run(["sfdisk", "--json", STICK], capture_output=True, text=True, check=True).stdout)["partitiontable"]["partitions"][2]["start"])
    tool, *rest = command
    return subprocess.run([tool, "-i", f"{STICK}@@{start * 512}", *rest], capture_output=True, text=True, check=True).stdout


def saved(name):
    return json.loads(on_stick("mtype", f"::agos/{name}"))


# Commands of each choice, to see that the machine has what was chosen, and nothing else.
COMMANDS = {
    "tailscale": "tailscale", "cloudflared": "cloudflared", "claude-code": "claude", "codex": "codex", "opencode": "opencode", "gemini-cli": "gemini", "pi": "pi", "qwen-code": "qwen",
    "goose": "goose", "aider": "aider", "gh": "gh", "nodejs": "pnpm tsc", "bun": "bun", "python": "uv ruff", "c": "gcc", "chromium": "chromium", "containers": "docker-compose", "shell": "ast-grep",
    "media": "ffmpeg", "rust": "cargo cargo-clippy rustfmt rust-analyzer", "go": "go gopls", "deno": "deno", "restic": "restic",
}  # fmt: skip


def servers_of(chosen):
    """The machine downloads these itself, at its first start."""
    return [i["id"] for g in BUNDLE for i in g["items"] if i["id"] in chosen and "first_start_mb" in i]


def first_start(chosen):
    """What the console says. Only some words: others are hard to read in its small letters."""
    return ("with your SSH key", "to see how the servers are now" if servers_of(chosen) else "to see this again")


def works(machine, name, chosen):
    """The installed system: its name, its own check, its configuration, and what was chosen for it."""
    machine.wait_for_ssh()
    done = machine.ssh("hostname; sudo -n id -u; ls -l /home/agent/agos /home/agent/agos/config")
    assert done.stdout.startswith(f"{name}\n0\n"), done
    items = {i["id"]: i for g in BUNDLE for i in g["items"]}
    servers = servers_of(chosen)
    if servers:
        states = " ".join(f"/var/lib/{s}/agos-state" for s in servers)
        machine.wait_until(lambda: machine.ssh(f"cat {states}").stdout.split() == ["running"] * len(servers), 600)
    check = machine.ssh("agos-check")
    print("\n".join(f"     {line}" for line in check.stdout.splitlines()))
    assert check.returncode == 0, check.stdout + check.stderr
    there = machine.ssh("for c in " + " ".join(COMMANDS.values()) + "; do command -v $c >/dev/null && echo $c; done; true").stdout.split()
    assert sorted(there) == sorted(c for i in chosen if i in COMMANDS for c in COMMANDS[i].split()), (there, chosen)
    if "rust" in chosen:
        # It also needs the linker of C.
        hello = machine.ssh("cd $(mktemp -d) && cargo init -q --vcs none --name hello && cargo run -q")
        assert hello.stdout == "Hello, world!\n", hello
    services = machine.ssh("cat /run/current-system/agos/services").stdout
    for item in items.values():
        if item["service"]:
            assert (f"\n{item['service']}" in f"\n{services}") == (item["id"] in chosen), (item["id"], services)
    apply = machine.ssh("agos apply ~/agos/config", 300)
    assert "live already" in apply.stdout, apply


def identity(machine):
    """What no two machines may share."""
    lines = machine.ssh("hostname; cat /etc/machine-id; cut -d' ' -f2 /etc/ssh/ssh_host_*_key.pub").stdout.split()
    assert len(lines) >= 3, lines
    return lines


def turn(machine, one, at="recommended"):
    """On the page for the software: goes from one line to another one, and presses Space there."""
    lines = [*START, *(i["id"] for g in BUNDLE for i in g["items"]), "back", "continue"]
    way = lines.index(one) - lines.index(at)
    machine.key("down" if way > 0 else "up", times=abs(way))
    machine.key("spc")


def choose_software(machine):
    """What the quick choices do, and then the choice of this test."""
    count = lambda n: f"{n} of {sum(len(g['items']) for g in BUNDLE)} chosen"  # noqa: E731
    # It starts at the option that is on. From another place these keys would choose something else.
    turn(machine, "goat")
    machine.picture("software-goat", count(len(START["goat"])))
    turn(machine, "rust", "goat")
    machine.picture("software-goat-rust", count(len(START["goat"]) + 2), without="Your own choice")
    if CHOICE == "default":
        turn(machine, "recommended", "rust")
        machine.picture("software-recommended", count(len(START["recommended"])), without="Your own choice")
        return START["recommended"]
    turn(machine, "minimal", "rust")
    turn(machine, "git", "minimal")
    turn(machine, "shell", "git")
    machine.picture("software-chosen", count(1))
    return ["ssh"]


def mouse_shows_when_it_moves(machine):
    still = machine.pixels()
    # As a hand does it: the page cannot tell from the first event alone that something moved. It goes to the
    # panel on the left: a box to tick gets darker under a mouse, also when the arrow is hidden.
    for _ in range(15):
        machine.mouse(-30, 0)
        time.sleep(0.1)
    machine.wait_until(lambda: machine.pixels() != still, 10)
    machine.picture("mouse", "Software")
    # The keys hide it again, so it was not there before.
    machine.key("down", "up")
    machine.wait_until(lambda: machine.pixels() == still, 10)


def proves(criterion):
    """After the last line that could show the opposite."""
    results.append(f"ok   {criterion}")


def no_program_that_only_its_maker_gives_away(machine):
    """Their recipes may be there, and so may our own settings for them."""
    downloads = json.loads(pathlib.Path("nix/downloads.json").read_text())
    text = machine.shell("ls /nix/store | cat; echo looked")
    names = [line[33:] for line in text.split() if len(line) > 33 and line[32] == "-" and not line.endswith(".drv")]
    assert len(names) > 500, text[-2000:]
    bad = [n for n in names for d in downloads if re.match(rf"{re.escape(d)}-[0-9]", n)]
    assert not bad, f"these must not be on the stick: {bad}"


def first():
    shutil.copyfile(IMAGE, STICK)
    KEY.unlink(missing_ok=True)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "test@laptop", "-f", KEY], check=True)
    on_stick("mcopy", f"{KEY}.pub", "::test.pub")
    new_disk("first")
    other = disk_with_data("first-other")
    before = fingerprint(other)
    with vm("first", "uefi", other=other) as machine:
        # So slow that the page says for a while what it does.
        machine.slow_disk(4 << 20)
        machine.wait_until(lambda: "graphical boot menu" in machine.log(), 60)
        machine.picture("menu", "Install agOS", "with safe graphics", "It starts by itself in")
        machine.slow_stick_when_linux_starts()
        machine.wait_for("screen starting", 180)
        machine.picture("starting", "Looking at this computer", "to see if it is empty")
        assert "screen form" not in machine.log()
        machine.slow_disk(0)
        machine.wait_for("screen form", 60)
        machine.picture("check", "Is this computer ready?", "Online, 192.0.2.15", without="The stick cannot keep")
        no_program_that_only_its_maker_gives_away(machine)
        # The page has a text and a way out when nothing answers it, and goes on by itself after that.
        machine.shell("systemctl stop agos-installer")
        machine.picture("no-answer", "The installer does not answer", "It tries again by itself", "restart the computer")
        machine.shell("systemctl start agos-installer")
        machine.picture("check-again", "Is this computer ready?", "Online, 192.0.2.15")
        machine.key("ret")
        # It suggests a zone of the country that it is in. Without an answer from the network, it would stay "UTC".
        machine.picture("machine", "Name and time zone", one_of=ZONES)
        # The list of time zones opens over the page, goes to what somebody types, and closes.
        machine.key("up", times=2)
        machine.key("spc")
        machine.type("asia/to")
        machine.picture("time-zones", "Asia/Tokyo")
        machine.key("esc")
        # The name: select all of it, and type another one.
        machine.key("up")
        machine.key("ctrl-a")
        machine.type("lab-1")
        machine.picture("machine-named", "lab-1")
        machine.key("ret")
        # With two disks, none is chosen before a person does it. The one with data shows what it has.
        machine.picture("disk", "Which disk?", "Everything on it is erased", "Test disk", "Old disk", "2 partitions", without="photos")
        # Linux gives the names sda and sdb in any order, so the test looks which one comes first.
        machine.key("spc")
        time.sleep(1)
        data_first = any(plain("photos") in plain(way) for way in read(machine.look("disk-first")))
        if not data_first:
            machine.key("down", "spc")
        machine.picture("disk-with-data", "Microsoft reserved", "ext4", "photos")
        machine.key("down" if data_first else "up", "spc")
        machine.picture("disk-chosen", "Test disk", without="photos")
        machine.key("ret")
        machine.picture("software", "Software", "Start with", "to download")
        mouse_shows_when_it_moves(machine)
        chosen = choose_software(machine)
        if CHOICE == "default":
            # The last page says it when something important is missing.
            assert BUNDLE[-1]["items"][0]["id"] == "git"
            turn(machine, "git")
            machine.picture("software-changed", f"{len(chosen) - 1} of {sum(len(g['items']) for g in BUNDLE)} chosen", "to download")
            above = len(START) + sum(len(g["items"]) for g in BUNDLE[:-1])
            machine.key("up", times=above)
            machine.picture("software-own", "Your own choice")
            machine.key("down", times=above)
            machine.key("ret")
            machine.picture("access-first", "Who can reach it?", "laptop")
            machine.key("ret")
            machine.picture("summary-warns", "Ready to install", "cannot work on code without Git")
            machine.key("esc")
            machine.picture("access-back", "Who can reach it?")
            machine.key("esc")
            machine.picture("software-back", "Your own choice")
            turn(machine, "git", "continue")
        machine.key("ret")
        machine.picture("access", "Who can reach it?", "laptop")
        if "tailscale" in chosen:
            machine.key("up", times=3)
            machine.picture("access-tailscale", "Use a reusable key for more than one machine")
            machine.key("down", times=3)
        # Without its only key it cannot go on. With the key again, the page does not say so any more.
        to_key = 6 + 2 * ("tailscale" in chosen)
        machine.key("up", times=to_key)
        machine.key("spc")
        machine.key("down", times=to_key)
        machine.key("ret")
        machine.picture("access-no-key", "SSH needs a key")
        machine.key("up")
        machine.key("spc")
        machine.picture("access-again", "Who can reach it?", "laptop", without="SSH needs a key")
        machine.key("down", times=to_key)
        machine.key("ret")
        machine.picture("summary", "Ready to install", "lab-1", "SSH with 1 key", "Erase Test disk and install")
        started = time.monotonic()
        machine.key("ret")
        machine.wait_for("screen working", 20)
        machine.picture("working", "Installing lab-1", "Leave the stick in")
        machine.wait_for("screen done", 1500, also=["screen failed"])
        print(f"--    first: installed in {time.monotonic() - started:.0f} s")
        machine.picture("done", "lab-1 is ready", "192.0.2.15", "Use this stick for your other machines")
        # The stick is still in, so the firmware has to choose the disk by itself.
        works(machine, "lab-1", chosen)
        (WORK / "identity").write_text("\n".join(identity(machine)))
        machine.picture("first-start", *first_start(chosen))
        machine.switch_off()
    assert fingerprint(other) == before, "the other disk is not the same any more"
    other.unlink()
    answers = saved("answers.json")
    assert (answers["name"], sorted(answers["bundle"]), len(answers["ssh_keys"])) == ("lab-1", sorted(chosen), 1), answers
    assert [m["name"] for m in saved("machines.json")["machines"]] == ["lab-1"]
    assert "secrets.json" not in on_stick("mdir", "-b", "::agos")


def again():
    with vm("first", "uefi", stick_first=True) as machine:
        machine.number = 50
        machine.wait_for("screen agos", 180, also=["screen countdown", "screen working"])
        machine.picture("has-agos", "This computer has agOS already", "Pull out the stick")
        machine.key("ret", "spc", "ret")
        time.sleep(40)
        assert not {"screen ask", "screen working"} & set(machine.log().splitlines())
        machine.pull_out()
        works(machine, "lab-1", saved("answers.json")["bundle"])
    remove_disk("first")


def second():
    new_disk("second")
    # This firmware starts only the first disk that it finds. On a real computer, a person chooses the stick.
    with vm("second", "bios", stick_first=True) as machine:
        powered_on = time.monotonic()
        machine.picture("menu", "Install agOS", "with safe graphics", "It starts by itself in")
        machine.wait_for("screen countdown", 240, also=["screen form", "screen ask"])
        machine.picture("countdown", "Installing agOS on this computer", "lab-2", "The disk is empty", "Press Enter to stop")
        started = time.monotonic()
        machine.wait_for("screen working", 30)
        machine.picture("working", "Installing agOS", "Leave the stick in")
        machine.wait_for("screen done", 1500, also=["screen failed"])
        print(f"--    second: installed in {time.monotonic() - started:.0f} s")
        machine.picture("done", "lab-2 is ready", "Pull out the stick")
        machine.pull_out()
        works(machine, "lab-2", saved("answers.json")["bundle"])
        minutes = (time.monotonic() - powered_on) / 60
        print(f"--    second: from power on to a machine that passes its check in {minutes:.1f} minutes")
        machine.picture("first-start", *first_start(saved("answers.json")["bundle"]))
        same = set(identity(machine)) & set((WORK / "identity").read_text().split())
        assert not same, f"both machines have {same}"
        assert minutes <= 15, f"{minutes:.1f} minutes"
        # Only what an owner gets counts.
        if CHOICE == "default":
            proves("S10.1 empty-machine-in-15-minutes")
    assert [m["name"] for m in saved("machines.json")["machines"]] == ["lab-1", "lab-2"]
    remove_disk("second")


def data():
    # The next free one, also when the part before this one has failed.
    name = f"lab-{len(saved('machines.json')['machines']) + 1}"
    new_disk("data")
    # A stick with another configuration, written by hand: a start option of the page, and Rust.
    bundle = [*START["goat"], "rust", *PRESETS["languages"]["rust"]]
    (WORK / "answers.json").write_text(json.dumps({**saved("answers.json"), "bundle": bundle}))
    on_stick("mcopy", "-o", WORK / "answers.json", "::agos/answers.json")
    raw = disk_with_data("data")
    subprocess.run(["qemu-img", "convert", "-O", "qcow2", raw, WORK / "data.qcow2"], check=True)
    raw.unlink()
    with vm("data", "uefi", screen=(1920, 1080)) as machine:
        machine.wait_for("screen ask", 180, also=["screen countdown", "screen form"])
        machine.picture("ask", "Erase this computer and install agOS?", "Test disk", "photos", "Press Enter to erase it and install")
        time.sleep(15)
        assert "screen working" not in machine.log()
        machine.key("ret")
        machine.wait_for("screen done", 1500, also=["screen failed"])
        machine.picture("done", f"{name} is ready", "Pull out the stick")
        works(machine, name, bundle)
        machine.picture("first-start", *first_start(bundle))
    remove_disk("data")
    # The criterion is about all kinds of machines. A result counts only for the same code.
    others = [pathlib.Path(f".agos/vm-stick-{part}") for part in ("again", "second")]
    if all(file.exists() and file.read_text().startswith(f"code {code()}\n") and "FAIL" not in file.read_text() for file in others):
        proves("S10.7 stick-installs-the-next-machine")


def code():
    return subprocess.run(["dev/goals", "code"], capture_output=True, text=True, check=True).stdout.strip()


def main():
    parts = {f.__name__: f for f in (first, again, second, data)}
    chosen = sys.argv[2:] or list(parts)
    SCREENS.mkdir(parents=True, exist_ok=True)
    WORK.mkdir(parents=True, exist_ok=True)
    for name in chosen:
        start = time.monotonic()
        # dev/goals counts a result only for the same code, and only with its end.
        now = code()
        results.clear()
        try:
            assert name == "first" or "first" not in broken, "it needs the part first"
            parts[name]()
            status = "ok  "
        except Exception as error:
            status = "FAIL"
            broken.add(name)
            print(f"{type(error).__name__}: {error}")
        results.append(f"{status} -     stick: {name} ({time.monotonic() - start:.0f} s)")
        print("\n".join(results), flush=True)
        pathlib.Path(f".agos/vm-stick-{name}").write_text("\n".join([f"code {now}", *results, "end"]) + "\n")
    if not broken and "data" in chosen:
        shutil.rmtree(WORK)
    sys.exit(bool(broken))


main()
