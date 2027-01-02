"""Puts agOS over SSH on virtual machines that run a stock Ubuntu. "dev/vm test remote" runs all of it, and
AGOS_PARTS="bios-install uefi-install" only these parts. It takes some hours, so no pull request waits for it. Parts
may run on several machines (parts.py), and AGOS_PARTS=none only says whether all of them passed for this code.
The one with BIOS has the layout of an old PC at home: /boot on a partition of its own, and LVM with / on ext4 and /home on XFS.

There is one machine at a time, with 8 GB of memory, as the limit in the plan says. Nothing here can reach
another computer: the ssh of this test has one way out, and that is the port of the machine on 127.0.0.1."""

import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import subprocess
import sys
import threading
import time

import parts

ROOT = Path(__file__).resolve().parents[2]
TOOLS = Path(sys.argv[1])
SHARED = Path("/agos")
# Not in .agos/: dev/remote would copy the disks back.
WORK = Path(os.environ.get("AGOS_IMAGES") or (SHARED if SHARED.is_dir() else Path("/tmp")) / f"remote-test-{ROOT.name}")
LOGS = ROOT / ".agos/remote"
KEY = WORK / "key"
PORT = 2322
# What QEMU gives here is what Linux shows of a PC that was sold with 8 GB.
MEMORY = 7835
SERIAL = {"bios": "TEST-BIOS-1", "uefi": "TEST-UEFI-1"}
# The way of the test into the machine, and of installer/remote too.
SSH_CONFIG = f"""Host studio
  ProxyCommand {WORK}/connect
  IdentityFile {KEY}
  IdentitiesOnly yes
  StrictHostKeyChecking accept-new
  UserKnownHostsFile {WORK}/known_hosts
Host *
  ProxyCommand false
"""
CONNECT = f"""#!{sys.executable}
import os, socket, sys, threading
link = socket.create_connection(("127.0.0.1", {PORT}))
def out():
    while data := link.recv(65536):
        while data:
            data = data[os.write(1, data):]
    os._exit(0)
threading.Thread(target=out, daemon=True).start()
while data := os.read(0, 65536):
    link.sendall(data)
link.shutdown(socket.SHUT_WR)
threading.Event().wait()
"""
CLOUD = """#cloud-config
hostname: studio
timezone: Asia/Ho_Chi_Minh
ssh_deletekeys: true
users:
  - name: user
    uid: 1001
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys: ["{key}"]
package_update: false
package_upgrade: false
"""


def run(*command, **options):
    return subprocess.run([str(c) for c in command], check=True, text=True, **options)


class Vm:
    """A PC. BIOS has a SATA disk and UEFI has NVMe, so the names of the disk differ too."""

    def __init__(self, name, firmware, disk, more=(), memory=MEMORY):
        self.name, self.console = name, LOGS / f"{name}.console"
        self.console.unlink(missing_ok=True)
        free = next(int(line.split()[1]) // 1024 for line in open("/proc/meminfo") if line.startswith("MemAvailable"))
        assert free > memory + 2000, f"only {free} MB of memory are free, and this VM needs {memory + 2000}. Stop another one first"
        control = WORK / "qmp"
        control.unlink(missing_ok=True)
        kind = f"nvme,drive=disk,serial={SERIAL['uefi']}" if firmware == "uefi" else f"ide-hd,bus=ide.0,drive=disk,serial={SERIAL['bios']}"
        command = [
            TOOLS / "bin/qemu-system-x86_64", "-name", name, "-machine", "q35,accel=kvm", "-global", "ICH9-LPC.noreboot=off", "-cpu", "host", "-smp", "4", "-m", memory,
            "-display", "none", "-vga", "std", "-chardev", f"socket,id=serial,path={WORK}/serial,server=on,wait=off,logfile={self.console}", "-serial", "chardev:serial", "-qmp", f"unix:{control},server,nowait",
            # For a person who wants to look: connect to "serial" or "monitor".
            "-monitor", f"unix:{WORK}/monitor,server,nowait",
            "-netdev", f"user,id=net,net=192.0.2.0/24,hostfwd=tcp:127.0.0.1:{PORT}-:22", "-device", "e1000e,id=nic,netdev=net",
            "-drive", f"file={disk},if=none,id=disk,format=qcow2,discard=unmap,cache=unsafe", "-device", f"{kind},bootindex=1", *more,
        ]  # fmt: skip
        if firmware == "uefi":
            settings = Path(f"{disk}.fd")
            if not settings.exists():
                shutil.copyfile(TOOLS / "variables", settings)
            command += ["-drive", f"if=pflash,format=raw,readonly=on,file={TOOLS}/firmware", "-drive", f"if=pflash,format=raw,file={settings}"]
        self.process = subprocess.Popen([str(c) for c in command], stdin=subprocess.DEVNULL)
        for _ in range(100):
            with contextlib.suppress(OSError):
                self.link = socket.socket(socket.AF_UNIX)
                self.link.connect(str(control))
                break
            time.sleep(0.1)
        self.replies, self.events = self.link.makefile("r"), []
        self.replies.readline()
        self.ask("qmp_capabilities")

    def ask(self, command, **arguments):
        self.link.sendall(json.dumps({"execute": command, "arguments": arguments}).encode() + b"\n")
        while True:
            reply = json.loads(self.replies.readline())
            assert "error" not in reply, f"{command}: {reply}"
            if "return" in reply:
                return reply["return"]
            if "event" in reply:
                self.events.append(reply["event"])

    def says(self, seconds=8):
        """Whether its console answers somebody who presses Enter."""
        before = self.console.stat().st_size

        def prompt():
            # The kernel can also write there, when it hangs.
            with open(self.console, "rb") as file:
                file.seek(before)
                return b"login:" in file.read()

        with socket.socket(socket.AF_UNIX) as line:
            line.connect(str(WORK / "serial"))
            line.sendall(b"\r")
            end = time.monotonic() + seconds
            while time.monotonic() < end and not prompt():
                time.sleep(0.2)
        return prompt()

    def cable(self, on):
        self.ask("set_link", name="nic", up=on)

    def stop(self):
        with contextlib.suppress(Exception):
            self.ask("quit")
        with contextlib.suppress(subprocess.TimeoutExpired):
            self.process.wait(10)
        self.process.kill()
        self.process.wait()


@contextlib.contextmanager
def vm(*args, **options):
    machine = Vm(*args, **options)
    try:
        yield machine
    except BaseException:
        with contextlib.suppress(Exception):
            machine.ask("screendump", filename=str(LOGS / f"{machine.name}.png"), format="png")
        raise
    finally:
        machine.stop()


# As in installer/remote: a machine that restarts does not always end its connections, so this side does it after 20 s.
SSH = ["ssh", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=4"]


def ssh(user, command, data=None, seconds=300, check=True):
    done = subprocess.run([*SSH, "-o", "LogLevel=ERROR", "-l", user, "studio", command],
                          input=data, stdin=subprocess.DEVNULL if data is None else None, capture_output=True, text=True, timeout=seconds)  # fmt: skip
    assert not check or done.returncode == 0, f"{user}: {command[:200]}\n{done.stdout[-2000:]}{done.stderr[-2000:]}"
    return done.stdout


def wait_for(user, seconds, command="true"):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        with contextlib.suppress(subprocess.TimeoutExpired):
            if ssh(user, f"{command} && echo here", seconds=15, check=False).strip().endswith("here"):
                return
        time.sleep(2)
    raise AssertionError(f"{user} cannot log in after {seconds} s")


# The old Linux.

LAYOUT = {"bios": ["/ ext4", "/boot ext4", "/home xfs"], "uefi": ["/ ext4", "/boot ext4"]}
TO_LVM = r"""set -euo pipefail
disk=/dev/disk/by-id/virtio-target
sfdisk -q "$disk" <<'P'
label: gpt
size=1MiB, type=21686148-6449-6E6F-744E-656564454649
size=1GiB, type=L
type=E6D6D379-F507-44C2-A23C-238F2A3DF928
P
udevadm settle
mkfs.ext4 -q "$disk-part2"
pvcreate -q "$disk-part3"
vgcreate -q ubuntu-vg "$disk-part3"
lvcreate -q -y -L 15G -n ubuntu-lv ubuntu-vg
lvcreate -q -y -L 8G -n home ubuntu-vg
mkfs.ext4 -q /dev/ubuntu-vg/ubuntu-lv
mkfs.xfs -q /dev/ubuntu-vg/home
mount /dev/ubuntu-vg/ubuntu-lv /mnt
mkdir /mnt/boot /mnt/home
mount "$disk-part2" /mnt/boot
mount /dev/ubuntu-vg/home /mnt/home
rsync -aHAXx / /mnt
rsync -aHAX /boot/ /mnt/boot --exclude /efi
cat >/mnt/etc/fstab <<F
UUID=$(blkid -s UUID -o value /dev/ubuntu-vg/ubuntu-lv) / ext4 defaults 0 1
UUID=$(blkid -s UUID -o value /dev/ubuntu-vg/home) /home xfs defaults 0 0
UUID=$(blkid -s UUID -o value "$disk-part2") /boot ext4 defaults 0 0
F
rm -f /mnt/etc/default/grub.d/40-force-partuuid.cfg
cat >/mnt/etc/systemd/system/swap-in-memory.service <<'U'
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'modprobe zram && echo 2G >/sys/block/zram0/disksize && mkswap /dev/zram0 && swapon /dev/zram0'
[Install]
WantedBy=multi-user.target
U
ln -s ../swap-in-memory.service /mnt/etc/systemd/system/multi-user.target.wants/
for d in dev proc sys run; do mount --rbind /$d /mnt/$d; done
chroot /mnt grub-install --target=i386-pc "$disk"
chroot /mnt update-initramfs -u
chroot /mnt update-grub
sync
systemctl poweroff
"""

FIXTURE = r"""set -euo pipefail
sudo systemctl disable --now apt-daily.timer apt-daily-upgrade.timer snapd.snap-repair.timer motd-news.timer fwupd-refresh.timer 2>/dev/null || true
sudo touch /etc/cloud/cloud-init.disabled
cd ~
git config --global user.name Test
git config --global user.email test@example.org
mkdir -p .goat2/worktrees .local/share/goat2-host/versions/old .codex .claude .config/gh .cache/pip code .local/bin
echo thread-1 >.goat2/threads.sqlite
echo state >.local/share/goat2-host/state
echo old-server >.local/share/goat2-host/versions/old/goat2-host
(umask 077; echo codex-login >.codex/auth.json; echo claude-login >.claude/.credentials.json; printf 'github.com:\n    user: nobody\n    oauth_token: gh-login\n' >.config/gh/hosts.yml)
git init -q --bare server.git
git init -q -b main code/app
cd code/app
echo .env >.gitignore
echo node_modules >>.gitignore
echo one >file
git add . && git commit -qm one
git remote add origin ~/server.git && git push -q origin main
echo two >file && git commit -qam "not pushed"
echo SECRET=1 >.env
mkdir -p node_modules/pkg && echo module >node_modules/pkg/index.js
git worktree add -q ~/.goat2/worktrees/task -b task
echo draft >~/.goat2/worktrees/task/draft
cd ~
mkdir -p site/node_modules/pkg && echo module >site/node_modules/pkg/index.js
echo cached >.cache/pip/file
mkdir -p tagged && printf 'Signature: 8a477f597d28d172789f06886806bc55\n' >tagged/CACHEDIR.TAG && echo x >tagged/entry
git init -q .cache/checkout && echo work >.cache/checkout/notes
echo hidden >.cache/.env.local
mkdir -p "odd names" && printf x >"odd names/a
b" && ln -s /home/user/code/app "odd names/link" && printf hard >"odd names/1" && ln "odd names/1" "odd names/2"
install -m 750 /dev/null script.sh && install -m 2775 -d shared
sudo sh -c 'echo root >/home/user/of-root; chmod 640 /home/user/of-root'
head -c 30000000 /dev/urandom >video
sudo sh -c 'mkdir -p /srv/data /opt/tool /var/lib/docker/volumes/db/_data /var/lib/docker/overlay2/layer /root/bin
echo served >/srv/data/file; echo tool >/opt/tool/run; echo table >/var/lib/docker/volumes/db/_data/table; echo layer >/var/lib/docker/overlay2/layer/file
echo mine >/root/bin/mine; echo local >/usr/local/bin/local
useradd -m you; echo theirs >/home/you/file
echo "0 3 * * * /home/user/script.sh" | crontab -u user -
mkdir -p /usr/src/fix; cd /usr/src/fix; git init -q .; echo fix >fix'
sync
"""
# Below the home folder of agent, with the owner and the mode that it must have. The first part must be there at the first start.
FIRST = {
    ".goat2/threads.sqlite": "thread-1", ".local/share/goat2-host/state": "state",
    ".codex/auth.json": "codex-login", ".claude/.credentials.json": "claude-login", ".config/gh/hosts.yml": "github.com:\n    user: nobody\n    oauth_token: gh-login", ".goat2/worktrees/task/draft": "draft",
}  # fmt: skip
REST = {
    "code/app/file": "two", "code/app/.env": "SECRET=1", ".cache/checkout/notes": "work",
    ".cache/.env.local": "hidden", "odd names/a\nb": "x", "odd names/link": None, "odd names/2": "hard", "of-root": "root",
}  # fmt: skip
NOT_BACK = [".cache/pip/file", "code/app/node_modules/pkg/index.js", "site/node_modules/pkg/index.js", "tagged/entry", ".local/share/goat2-host/versions/old/goat2-host"]
KEPT = {
    "home/user/.cache/pip/file": "cached", "home/user/code/app/node_modules/pkg/index.js": "module", "home/user/site/node_modules/pkg/index.js": "module", "home/user/tagged/entry": "x",
    "home/user/.local/share/goat2-host/versions/old/goat2-host": "old-server", "srv/data/file": "served", "opt/tool/run": "tool", "home/you/file": "theirs",
    "var/lib/docker/volumes/db/_data/table": "table", "root/bin/mine": "mine", "usr/local/bin/local": "local", "usr/src/fix/fix": "fix",
    "var/spool/cron/crontabs/user": None, "etc/fstab": None,
}  # fmt: skip
# Every file that is not a program or a log, with its content. Run on the old Linux before and after.
MANIFEST = r"""
import hashlib, os, stat, json
found = {}
def visit(folder):
    for e in sorted(os.scandir(folder), key=lambda e: e.name):
        i = e.stat(follow_symlinks=False)
        if e.path in ("/proc", "/sys", "/dev", "/run", "/snap", "/var/log", "/usr/share", "/usr/lib", "/tmp", "/var/tmp", "/var/lib/systemd", "/var/lib/private",
                      "/.agos-remote", "/boot/agos-remote", "/boot/grub/custom.cfg", "/boot/grub/grubenv", "/var/lib/snapd", "/var/lib/chrony", "/var/lib/NetworkManager",
                      "/var/cache", "/var/lib/fwupd", "/var/lib/ubuntu-release-upgrader", "/var/lib/update-notifier", "/var/lib/landscape", "/etc/ld.so.cache"):
            continue
        what = [oct(i.st_mode), i.st_uid, i.st_gid]
        if stat.S_ISREG(i.st_mode): what += [i.st_size, i.st_mtime_ns, hashlib.sha256(open(e.path, "rb").read()).hexdigest()]
        if stat.S_ISLNK(i.st_mode): what.append(os.readlink(e.path))
        found[e.path] = what
        if stat.S_ISDIR(i.st_mode): visit(e.path)
visit("/")
print(json.dumps(found))
"""


def manifest():
    return json.loads(ssh("user", "sudo python3 -", MANIFEST))


def nothing_of_ours():
    """After the plan. What an install leaves behind for the next try is not in the manifest."""
    found = ssh("user", "ls -d /.agos-remote /boot/agos-remote /boot/grub/custom.cfg 2>/dev/null; sudo grub-editenv /boot/grub/grubenv list; systemctl list-units --all 'agos*' --plain --no-legend")
    assert "agos" not in found and "custom.cfg" not in found and "next_entry=" not in found.replace("next_entry=\n", ""), found


def same(before, after):
    changed = {p: (before.get(p), after.get(p)) for p in before.keys() | after.keys() if before.get(p) != after.get(p)}
    assert not changed, f"changed on the old Linux: {dict(list(changed.items())[:10])}"


def disk(firmware, name):
    """A new copy of the old Linux. Making the first one takes some minutes, so it stays."""
    recipe = [str(image(firmware)), CLOUD, TO_LVM, FIXTURE, (ROOT / "nix/server.sh").read_text()]
    base = WORK / f"old-{firmware}-{hashlib.sha256(json.dumps(recipe).encode()).hexdigest()[:12]}.qcow2"
    if not base.exists():
        for old in WORK.glob(f"old-{firmware}*"):
            old.unlink()
        make_old(firmware, base)
    # Only the disk of the last part stays, for somebody who looks for the reason of a failure.
    for old in WORK.glob("*.qcow2*"):
        if not old.name.startswith("old-"):
            old.unlink()
    copy = WORK / f"{name}.qcow2"
    copy.unlink(missing_ok=True)
    run(TOOLS / "bin/qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", base, copy)
    if firmware == "uefi":
        shutil.copyfile(f"{base}.fd", f"{copy}.fd")
    (WORK / "known_hosts").unlink(missing_ok=True)
    shutil.rmtree(WORK / "state", ignore_errors=True)
    return copy


def image(firmware):
    return (TOOLS / ("newer" if firmware == "bios" else "image")).resolve()


def make_old(firmware, base):
    seed = WORK / "seed"
    seed.mkdir(exist_ok=True)
    (seed / "user-data").write_text(CLOUD.format(key=KEY.with_suffix(".pub").read_text().strip()))
    (seed / "meta-data").write_text("instance-id: studio\nlocal-hostname: studio\n")
    run(TOOLS / "bin/xorriso", "-as", "genisoimage", "-quiet", "-output", WORK / "seed.iso", "-volid", "cidata", "-joliet", "-rock", seed / "user-data", seed / "meta-data",
        stderr=subprocess.DEVNULL)  # fmt: skip
    cd = ["-drive", f"file={WORK}/seed.iso,if=virtio,format=raw,readonly=on"]
    new = Path(f"{base}.new")
    new.unlink(missing_ok=True)
    Path(f"{new}.fd").unlink(missing_ok=True)
    (WORK / "known_hosts").unlink(missing_ok=True)
    if firmware == "uefi":
        run(TOOLS / "bin/qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", image(firmware), new, "26G")
        first = new
    else:
        first = WORK / "cloud.qcow2"
        first.unlink(missing_ok=True)
        run(TOOLS / "bin/qemu-img", "create", "-q", "-f", "qcow2", "-F", "qcow2", "-b", image(firmware), first, "12G")
        run(TOOLS / "bin/qemu-img", "create", "-q", "-f", "qcow2", new, "26G")
        cd += ["-drive", f"file={new},if=none,id=target,format=qcow2,cache=unsafe", "-device", "virtio-blk-pci,drive=target,serial=target"]
    with vm(f"make-{firmware}", firmware, first, cd) as machine:
        wait_for("user", 300)
        ssh("user", "cloud-init status --wait >/dev/null; true", seconds=300)
        # Both end with a clean power off, or the new host keys are not on the disk yet.
        ssh("user", "sudo bash -s", TO_LVM if firmware == "bios" else "systemctl poweroff", 900, check=False)
        machine.process.wait(120)
    if firmware == "bios":
        first.unlink()
    with vm(f"fill-{firmware}", firmware, new) as machine:
        wait_for("user", 300)
        layout = ssh("user", "findmnt -rno TARGET,FSTYPE -t ext4,xfs").split("\n")
        assert sorted(filter(None, layout)) == LAYOUT[firmware], f"the old Linux has other file systems: {layout}"
        assert firmware == "uefi" or "zram" in ssh("user", "cat /proc/swaps"), "the old Linux has no swap in memory"
        ssh("user", "bash -s", FIXTURE)
        # The real GOAT server, so that it is a host with an identity of its own.
        server = "mkdir -p /tmp/goat2 && STATE_DIRECTORY=/tmp/goat2 timeout {} bash -s goat2 {}"
        ssh("user", server.format(1800, "--only-get"), (ROOT / "nix/server.sh").read_text(), seconds=1900)
        ssh("user", server.format(60, ""), (ROOT / "nix/server.sh").read_text(), check=False)
        ssh("user", "test -s ~/.goat2/environment-id || { cat /tmp/goat2/agos-state; exit 1; }")
        ssh("user", "sudo systemctl poweroff", check=False)
        machine.process.wait(120)
    if firmware == "uefi":
        Path(f"{new}.fd").rename(f"{base}.fd")
    new.rename(base)


# A tailnet of our own, only on this computer. The machine sees it at 192.0.2.2.
TAILNET_PORT = 2323
DERP = "regions: {900: {regionid: 900, regioncode: test, regionname: test, nodes: [{name: one, regionid: 900, hostname: 192.0.2.2}]}}"
SIGN_IN = r"""set -euo pipefail
sudo tar -xzf - --strip-components=1 -C /usr/bin --wildcards '*/tailscale' '*/tailscaled'
sudo tee /etc/systemd/system/tailscaled.service >/dev/null <<U
[Service]
ExecStart=/usr/bin/tailscaled --state=/var/lib/tailscale/tailscaled.state --no-logs-no-support
RuntimeDirectory=tailscale
StateDirectory=tailscale
[Install]
WantedBy=multi-user.target
U
sudo systemctl enable -q --now tailscaled
"""


def headscale(*command):
    return run(TOOLS / "bin/headscale", "-c", WORK / "headscale/config.yaml", *command, capture_output=True).stdout


@contextlib.contextmanager
def tailnet():
    folder = WORK / "headscale"
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir()
    (folder / "derp.yaml").write_text(DERP)
    # The rules of this repository find private addresses, and this range looks like one.
    settings = dict(
        server_url=f"http://192.0.2.2:{TAILNET_PORT}", listen_addr=f"127.0.0.1:{TAILNET_PORT}", metrics_listen_addr="", grpc_listen_addr="127.0.0.1:0",
        noise=dict(private_key_path=f"{folder}/noise"), prefixes=dict(v4=f"100.{64}.0.0/10", allocation="sequential"), unix_socket=f"{folder}/socket",
        derp=dict(server=dict(enabled=False), urls=[], paths=[f"{folder}/derp.yaml"], auto_update_enabled=False), disable_check_updates=True,
        database=dict(type="sqlite", sqlite=dict(path=f"{folder}/db")), dns=dict(magic_dns=False, override_local_dns=False, base_domain="test.example"),
    )  # fmt: skip
    (folder / "config.yaml").write_text(json.dumps(settings))
    with open(LOGS / "headscale.log", "w") as log:
        server = subprocess.Popen([TOOLS / "bin/headscale", "-c", folder / "config.yaml", "serve"], stdout=log, stderr=log)
    try:
        for _ in range(100):
            if (folder / "socket").exists():
                break
            time.sleep(0.1)
        headscale("users", "create", "test")
        yield
    finally:
        server.kill()
        server.wait()


def sign_in():
    key = headscale("preauthkeys", "create", "--user", "1").strip().splitlines()[-1]
    with open(TOOLS / "tailscale", "rb") as file:
        subprocess.run([*SSH, "-l", "user", "studio", SIGN_IN], stdin=file, check=True, timeout=120)
    ssh("user", f"sudo tailscale up --login-server http://192.0.2.2:{TAILNET_PORT} --auth-key {key} --timeout 60s")


# The command.


class Command:
    """installer/remote, and what it says while it runs."""

    def __init__(self, *more, log):
        self.name, self.lines, self.times = log, [], []
        self.log = open(LOGS / f"{log}.log", "a")
        self.process = subprocess.Popen([sys.executable, "-B", ROOT / "installer/remote", "user@studio", *more], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, text=True, env=dict(os.environ, AGOS_REMOTE_STATE=str(WORK / "state")))  # fmt: skip
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        for line in self.process.stdout:
            self.log.write(line)
            self.log.flush()
            self.lines.append(line.rstrip("\n"))
            self.times.append(time.monotonic())

    def until(self, text, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            for i, line in enumerate(self.lines):
                if any(t in line + "\n" for t in ([text] if isinstance(text, str) else text)):
                    return self.times[i]
            assert self.process.poll() is None or self.reader.is_alive(), f"it ended without {text!r}:\n{self.text()}"
            time.sleep(0.2)
        raise AssertionError(f"no {text!r} after {seconds} s:\n{self.text()}")

    def erasing(self, seconds):
        """It shows most steps, but not one that takes less than 2 seconds."""
        self.until("From here on", seconds)
        self.until(("  Erase the disk\n", "  Make the file systems\n", "  base\n"), 60)

    def text(self):
        return "\n".join(self.lines)

    def end(self, seconds, fails=None):
        """`fails` is the reason that it must give. Without it, the command must do its work."""
        try:
            self.process.wait(seconds)
        except subprocess.TimeoutExpired:
            self.kill()
            raise AssertionError(f"it does not end:\n{self.text()}") from None
        self.reader.join(5)
        assert (self.process.returncode == 0) == (fails is None), f"it ended with {self.process.returncode}:\n{self.text()}"
        assert fails is None or fails in self.text(), f"it fails, and not because of {fails!r}:\n{self.text()}"
        return self.text()

    def kill(self):
        """As a power cut of this computer: also its connections are gone."""
        subprocess.run(["pkill", "-KILL", "-P", str(self.process.pid)])
        self.process.kill()


LOOK = """
import json, os, sys
found = {}
for path in json.load(sys.stdin):
    if os.path.lexists(path):
        info = os.lstat(path)
        found[path] = [info.st_uid, oct(info.st_mode)[-4:], open(path).read().strip() if os.path.isfile(path) else None]
print(json.dumps(found))
"""


def installed(old):
    """The new system has all that the old one was."""
    assert ssh("agent", "hostname").strip() == "studio", "it has another name"
    assert ssh("agent", "readlink /home/user").strip() == "/home/agent", "the old home folder is no link to the new one"
    now = identity("agent")
    assert now == old, f"it is another machine now: {[name for name in old if now[name] != old[name]]}"
    if old["tailnet"]:
        assert json.loads(ssh("agent", "tailscale status --json --peers=false"))["BackendState"] == "Running", "it is not in its tailnet"
        # A machine that signs in again is a second one there.
        nodes = json.loads(headscale("nodes", "list", "-o", "json"))
        assert len(nodes) == 1, f"the tailnet has it more than once: {nodes}"
    goat = bool(old["/home/user/.goat2/environment-id"])
    # A GOAT that finds no identity makes a new one, and then it is another host.
    assert ssh("agent", "systemctl is-active goat2", check=False).strip() == ("active" if goat else "inactive"), f"GOAT runs, or not: it was there: {goat}"
    if goat:
        # It came with the install: agOS has not downloaded it again at its first start.
        newer = ssh("agent", "sudo find /var/lib/goat2 -name 'files-*' -newer /var/lib/agos/restored; sudo ls /var/lib/goat2")
        assert newer.startswith("agos-state\nfiles-"), f"agOS got the GOAT server again: {newer}"
    names = [*FIRST, *REST, *NOT_BACK, "script.sh", "shared"]
    found = json.loads(ssh("agent", f"cd /home/user && sudo python3 -c {shlex.quote(LOOK)}", json.dumps(names)))
    for name, content in (FIRST | REST).items():
        if not goat and "goat2" in name:
            continue
        assert name in found, f"{name} is not there"
        assert content is None or found[name][2] == content, f"{name}: {found[name]}"
        assert found[name][0] == (0 if name == "of-root" else 1000), f"{name} belongs to {found[name][0]}"
    assert [found[n][1] for n in ("script.sh", "shared", ".codex/auth.json", "of-root")] == ["0750", "2775", "0600", "0640"], f"files have other modes: {found}"
    assert not found.keys() & set(NOT_BACK), f"it is back, and the rules leave it out: {found.keys() & set(NOT_BACK)}"
    others = ssh("agent", "sudo find /home/agent -not -user agent -printf '%u %P\\n'").splitlines()
    assert others == ["root of-root"], f"the home folder has files that do not belong to agent: {others[:20]}"
    ssh("agent", "mkdir -p ~/.local/share/new ~/.config/new ~/.cache/new && rmdir ~/.local/share/new ~/.config/new ~/.cache/new")
    # State has the paths of the old home folder in it: the worktree of Git, for example.
    assert ssh("agent", "git -C /home/user/code/app log --format=%s origin/main..main").strip() == "not pushed", "the commit that is not pushed is not there"
    if goat:
        out = ssh("agent", "cd /home/user/.goat2/worktrees/task && git status --short && git -C /home/user/code/app worktree list")
        assert "?? draft" in out and "/home/user/.goat2/worktrees/task" in out, out
    left = ssh("agent", "ls -ld /.agos-remote /boot/agos-remote 2>/dev/null; sudo grep -rl 'agOS installer' /boot/grub /boot/loader 2>/dev/null; true")
    assert left == "", f"the installer is still on the disk: {left}"
    checks = ssh("agent", "agos-check")
    print(checks, end="")
    assert "Warning: Codex" not in checks, "Codex does not start with the settings of its owner"


def private_copy(text):
    """On the computer that runs the command."""
    state = WORK / "state/studio"
    folder = next(state.glob("files-*"))
    for path in [state, folder, *folder.iterdir()]:
        assert path.stat().st_mode & 0o077 == 0, f"{path} is not private"
    out = WORK / "kept"
    shutil.rmtree(out, ignore_errors=True)
    out.mkdir()
    subprocess.run([TOOLS / "bin/tar", "-x", "--zstd", "-f", folder / "kept.tar.zst", "-C", out, "--no-same-owner", *KEPT], check=True, env=dict(os.environ, PATH=f"{TOOLS}/bin"))
    for name, content in KEPT.items():
        assert content is None or (out / name).read_text().strip() == content, f"{name} in the copy has other content"
    shutil.rmtree(out)
    names_files(text)


def names_files(text):
    """The plan says of each file what happens to it. What is in no copy matters most."""
    for name in ("/usr", "/boot", "/var/lib/docker", "/var/cache", "/usr/local", "/srv", "/etc", "/home/you", "~/.goat2", "~/code", "~/video", "~/.cache"):
        assert re.search(rf"^ +[\d.]+ [KMG]B  {re.escape(name)}(/|$)", text, re.M), f"{name} is not in the plan:\n{text}"
    assert "LOST       what 1 container wrote outside of a volume: db." in text, text
    assert "open to other machines: db 8080\n" in text and " open_ports: [8080]\n" in text, text


IDENTITY = ["/etc/ssh/ssh_host_ed25519_key.pub", "/etc/ssh/ssh_host_rsa_key.pub", "/home/user/.goat2/environment-id"]


# Half of the parts do without the GOAT server: it is a big download, and says nothing about them.
NO_GOAT = "rm -rf ~/.goat2 ~/.local/share/goat2-host ~/.local/bin/goat2* && git -C ~/code/app worktree prune"


# The settings of its owner. agOS has its own for both programs, in /etc.
OWN = {".codex/config.toml": "hide_agent_reasoning = true\n", ".claude/settings.json": '{"cleanupPeriodDays": 99}\n'}
# agOS keeps its config in ~/agos/config, so the old file there cannot come back.
TAKEN = "mkdir -p ~/agos/config && echo of the old Linux >~/agos/config/machines.blood" + "".join(f" && printf %s {shlex.quote(text)} >~/{name}" for name, text in OWN.items())


def keeps_own():
    for name, text in OWN.items():
        found = ssh("agent", f"cat ~/{name}", check=False)
        assert found == text, f"the settings of the owner in ~/{name} are not what they were: {found!r}"


# A container that exists, for the plan: one port for everybody, and one for its own machine.
PORTS = {"80/tcp": [{"HostIp": "", "HostPort": "8080"}], "5432/tcp": [{"HostIp": "127.0.0.1", "HostPort": "5432"}]}
CONTAINER = "sudo mkdir -p /var/lib/docker/containers/0123" + "".join(
    f" && echo {shlex.quote(json.dumps(content))} | sudo tee /var/lib/docker/containers/0123/{name} >/dev/null"
    for name, content in (("config.v2.json", {"Name": "/db"}), ("hostconfig.json", {"PortBindings": PORTS})))  # fmt: skip


def local_clock(zone):
    """A computer that also has Windows keeps its clock in local time, so the installer finds it wrong by hours."""
    # The kernel learns only at its start that the clock is in local time. Until then it writes UTC when the time service
    # has an answer, also minutes after this. So there is no service until the next start, and a new time ends its state.
    services = ssh("user", "systemctl list-unit-files --plain --no-legend chrony.service systemd-timesyncd.service | cut -d' ' -f1", check=False).split()
    assert services, "the old Linux has neither chrony nor systemd-timesyncd"
    ssh("user", f"sudo systemctl stop {' '.join(services)} && sudo date -s @$(date +%s.%N)")
    assert ssh("user", "timedatectl show --property=NTPSynchronized --value").strip() == "no", "the kernel can still write the clock"
    ssh("user", f"sudo timedatectl set-timezone {zone} && sudo timedatectl set-local-rtc 1")
    assert abs(clock_error()) > 6 * 3600, "the clock of the computer is not in local time"


def no_timers():
    """What the old Linux does each day writes files, such as its backup of dpkg at midnight. With these timers, a test at
    that time, or the first start after it, would find them as a change of ours."""
    timers = "systemctl list-unit-files --type=timer --plain --no-legend | cut -d' ' -f1"
    ssh("user", f"{timers} | xargs sudo systemctl mask --now; sudo systemctl reset-failed")
    left = ssh("user", "systemctl list-timers --plain --no-legend; systemctl --failed --plain --no-legend")
    assert not left.strip(), f"the old Linux still has timers: {left}"


def clock_error():
    """How far the clock of the computer is from UTC, in seconds."""
    return int(ssh("user", "sudo cat /sys/class/rtc/rtc0/since_epoch")) - time.time()


def keeps_clock(command, clock):
    """Until the restart into the installer, a change of the clock comes from the old Linux. After it, only from ours."""
    def look():
        with contextlib.suppress(subprocess.TimeoutExpired):
            found = ssh("user", "sudo cat /sys/class/rtc/rtc0/since_epoch", seconds=3, check=False).strip()
            if found.isdigit():
                now = int(found) - time.time()
                assert abs(now - clock) < 60, f"the old Linux changed its clock before the restart: from {clock:.0f} s to {now:.0f} s"
                return now

    last = None
    while "restarts into the installer" not in command.text() and command.process.poll() is None:
        last = look() or last
        time.sleep(0.5)
    last = look() or last
    assert last is not None, f"nobody has seen the clock before the restart:\n{command.text()}"
    print(f"--    {command.name}: the clock was {last:.0f} s from UTC right before the restart")


def identity(user="user"):
    found = {name: ssh(user, f"sudo cat {name} 2>/dev/null || true") for name in IDENTITY}
    return found | {"tailnet": ssh(user, "tailscale ip -4 2>/dev/null || true")}


# The parts.


def looks(firmware):
    """The plan changes nothing."""
    with vm(f"{firmware}-plan", firmware, disk(firmware, "plan")):
        wait_for("user", 300)
        time.sleep(20)
        no_timers()
        ssh("user", CONTAINER)
        before = manifest()
        text = Command(log=f"{firmware}-plan").end(300)
        assert f"--erase {SERIAL[firmware]}" in text and "Nothing was changed" in text, text
        names_files(text)
        same(before, manifest())
        nothing_of_ours()
        wrong = Command("--erase", "WRONG", log=f"{firmware}-plan").end(300, "is not the serial number of its disk")
        assert "Nothing was changed" in wrong, wrong
        same(before, manifest())
        nothing_of_ours()


def comes_back(name, firmware, because, act=lambda machine, command: None, breaking=None, zone=None, after=lambda: None):
    """`act` or `breaking` spoils an install before the erase, and the old Linux must be there again by itself. `because` is
    what somebody can read about the reason: on the screen, or from the command."""
    with vm(name, firmware, disk(firmware, name)) as machine:
        wait_for("user", 300)
        time.sleep(20)
        ssh("user", NO_GOAT)
        no_timers()
        if breaking:
            ssh("user", "sudo bash -s", breaking)
        if zone:
            local_clock(zone)
            clock = clock_error()
        before = manifest()
        boot = ssh("user", "cat /proc/sys/kernel/random/boot_id")
        command = Command("--erase", SERIAL[firmware], log=name)
        started = time.monotonic()
        if zone:
            keeps_clock(command, clock)
        act(machine, command)
        end = time.monotonic() + 900
        while ssh("user", "cat /proc/sys/kernel/random/boot_id", check=False) in ("", boot):
            assert time.monotonic() < end, f"the old Linux did not come back:\n{command.text()}"
            time.sleep(3)
        print(f"--    {name}: the old Linux is back after {time.monotonic() - started:.0f} s")
        same(before, manifest())
        if zone:
            now = clock_error()
            assert abs(now - clock) < 60, f"the installer has changed the clock of the computer: from {clock:.0f} s to {now:.0f} s"
        # GRUB has forgotten the installer.
        assert "next_entry=agos-remote" not in ssh("user", "sudo grub-editenv /boot/grub/grubenv list"), "GRUB would start the installer again"
        if name == "killed":
            # Nobody has cleaned up here, and also the next start is the old Linux.
            boot = ssh("user", "cat /proc/sys/kernel/random/boot_id").strip()
            ssh("user", "sudo systemctl reboot", check=False)
            time.sleep(5)
            wait_for("user", 200, f"test $(cat /proc/sys/kernel/random/boot_id) != {boot}")
            same(before, manifest())
        else:
            text = command.end(900, "nothing was erased")
            assert "old Linux" in text, text
            assert "custom.cfg" not in ssh("user", "ls /boot/grub"), "the menu of GRUB still has the installer"
        said = machine.console.read_text(errors="replace") + command.text()
        for words, there in because.items():
            assert (words in said) == there, f"{words!r} is {'not ' * there}there:\n{command.text()}"
        after()


# On the screen: the installer has started, and it has waited for somebody.
STARTED, TIMER = "agOS installer: in memory", "agOS installer: back to the old Linux"
# Nothing else runs from here on, also not what counts the seconds. Only the watchdog can end it. The kernel keeps 5% of
# each processor for normal programs (the "fair server", since 6.12), and with these the machine is slow, but it does not hang.
HANG = """echo -1 >/proc/sys/kernel/sched_rt_runtime_us
for f in /sys/kernel/debug/sched/fair_server/cpu*/runtime; do echo 0 >$f; done
exec chrt -f 99 sh -c 'for c in $(seq 0 $(($(nproc) - 1))); do taskset -c $c chrt -f 98 sh -c "while :; do :; done" </dev/null >/dev/null 2>&1 & done'"""


def hangs(machine):
    """A real one: nothing answers any more, and then the watchdog of the computer ends it."""
    assert machine.says(), "its console did not answer before the hang"
    resets, tried = machine.events.count("WATCHDOG"), []
    for _ in range(6):
        started = time.monotonic()
        # It can hang before it says that the command has ended. And an installer that has just started can refuse a login.
        try:
            done = subprocess.run([*SSH, "-l", "root", "studio", HANG], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)
            tried.append(f"ssh ended with {done.returncode}: {done.stdout}{done.stderr}")
        except subprocess.TimeoutExpired:
            tried.append("ssh did not end")
        # The loops need a moment until they have all processors.
        time.sleep(5)
        answers = ["its console"] if machine.says() else []
        with contextlib.suppress(subprocess.TimeoutExpired):
            answers += ["SSH"] if "here" in ssh("root", "echo here", seconds=10, check=False) else []
        machine.ask("query-status")
        assert machine.events.count("WATCHDOG") == resets, "the watchdog was faster than this test"
        if not answers:
            break
        tried[-1] += f", and then {' and '.join(answers)} answered"
    else:
        raise AssertionError("the machine did not hang: " + "; ".join(tried))
    while machine.events.count("WATCHDOG") == resets:
        assert time.monotonic() - started < 200, "the machine hangs, and its watchdog does nothing"
        time.sleep(1)
        machine.ask("query-status")
    print(f"--    {machine.name}: it hung ({'; '.join(tried)}), and its watchdog restarted it after {time.monotonic() - started:.0f} s")


def killed():
    def act(machine, command):
        # The clock is right from here on.
        command.until("Copy the files that come first", 1800)
        command.kill()

    # The clock goes back by 7 hours in the installer. It must not wait for these.
    comes_back("killed", "bios", {TIMER: True}, act, zone="Asia/Ho_Chi_Minh")


def check_fails():
    """The last check before the erase says no. The same command must work again after that."""
    def act(machine, command):
        command.until("Copy the files that come first", 1800)
        ssh("root", "printf '#!/bin/sh\necho the last check says no >&2\nexit 1\n' >/tmp/no && chmod 755 /tmp/no && mount --bind /tmp/no $(readlink -f $(command -v agos-install-system))")

    def again():
        text = Command(log="check-fails").end(300)
        assert f"--erase {SERIAL['uefi']}" in text and "Nothing was changed" in text, text

    # Here the clock goes forward by 7 hours, and nobody has been here for so long.
    comes_back("check-fails", "uefi", {"the last check says no": True}, act, zone="America/Phoenix", after=again)


def no_network():
    def act(machine, command):
        command.until("restarts into the installer", 1800)
        machine.cable(False)
        # Long enough for the start and the 150 seconds after it.
        time.sleep(330)
        machine.cable(True)

    comes_back("no-network", "uefi", {TIMER: True}, act)


def hang():
    def act(machine, command):
        command.until("Check the network and the clock", 1800)
        hangs(machine)

    comes_back("hang", "uefi", {STARTED: True, TIMER: False}, act)


# What the old Linux does while it stops, after its last check.
AT_THE_END = """cat >/etc/systemd/system/break.service <<'U'
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStop=/bin/sh -c 'WHAT'
[Install]
WantedBy=multi-user.target
U
systemctl enable --now break.service
"""


def at_the_end(what):
    return AT_THE_END.replace("WHAT", what)


def other_byte(name):
    return at_the_end(f"printf X | dd of=/.agos-remote/{name} bs=1 seek=90000000 conv=notrunc")


def broken_image():
    comes_back("broken-image", "bios", {"agOS installer: checking": True, "agOS installer: failed, restarting": True, STARTED: False}, breaking=other_byte("store.squashfs"))


def broken_kernel():
    """GRUB cannot load it, and nobody is there to choose something in its menu."""
    comes_back("broken-kernel", "bios", {"agOS installer: copying": False, "the installer did not start": True}, breaking=at_the_end("head -c 5000000 /dev/zero >/boot/agos-remote/kernel; sync"))


def unclean():
    """A power cut while the old Linux stops. Its journal has changes that a copy would not have, so it writes them back itself."""
    stop = "for f in / /home; do fsfreeze -f $f; fsfreeze -u $f; done; date >/var/tmp/late; date >/home/.late; rm /home/.late; sync; echo b >/proc/sysrq-trigger"
    comes_back("unclean", "bios", {STARTED: True, "was not shut down cleanly": True}, breaking=at_the_end(stop))


def little_memory():
    # The plan takes it for text that gets small.
    comes_back("little-memory", "uefi", {"the files that travel in memory do not fit": True}, breaking="head -c 4200000000 /dev/urandom >/home/user/.codex/big; chown user: /home/user/.codex/big")


def bios_install():
    """The connection breaks when the erase begins, and it ends without us. Then the same command goes on."""
    with tailnet(), vm("bios-install", "bios", disk("bios", "bios-install")) as machine:
        wait_for("user", 300)
        sign_in()
        ssh("user", TAKEN)
        ssh("user", CONTAINER)
        old = identity()
        command = Command("--erase", SERIAL["bios"], log="bios-install")
        command.erasing(1500)
        command.kill()
        machine.cable(False)
        plan = command.text()
        time.sleep(60)
        # agOS confirms itself only when somebody can reach it.
        machine.cable(True)
        text = Command("--erase", SERIAL["bios"], log="bios-install").end(1800)
        finished(text, "bios")
        installed(old)
        private_copy(plan)
        restarts(old)


def uefi_install():
    with tailnet(), vm("uefi-install", "uefi", disk("uefi", "uefi-install")):
        wait_for("user", 300)
        sign_in()
        ssh("user", TAKEN)
        ssh("user", CONTAINER)
        # More than the memory holds beside the installer, so it comes back when agOS runs.
        big = ssh("user", "head -c 3500000000 /dev/urandom | tee ~/big | sha256sum")
        old = identity()
        text = Command("--erase", SERIAL["uefi"], log="uefi-install").end(2700)
        finished(text, "uefi")
        assert "Send the rest of the home folder" in text, text
        assert ssh("agent", "sha256sum <~/big") == big, "the big file has other bytes"
        installed(old)
        private_copy(text)
        restarts(old)


def finished(text, name):
    away, copy = map(float, re.search(r"away for ([\d.]+) minutes, and ([\d.]+) of them", text).groups())
    print(f"--    {name}: away for {away} minutes, {copy} of them for the copy of the files")
    assert away - copy <= 15, "it was away for more than 15 minutes"
    # Not lost without a word.
    assert "files were there already" in text, text
    assert "agos/config/machines.blood" in ssh("agent", "cat /var/lib/agos/not-put-back").splitlines(), "the list does not name the file that was there already"
    assert "of the old Linux" not in ssh("agent", "cat ~/agos/config/machines.blood"), "the old file is in the place of the new config"
    keeps_own()


def restarts(old):
    """It is really off the disk: the next start needs nothing of the installer."""
    boot = ssh("agent", "cat /proc/sys/kernel/random/boot_id")
    ssh("agent", "sudo systemctl reboot", check=False)
    time.sleep(5)
    wait_for("agent", 200, f"test $(cat /proc/sys/kernel/random/boot_id) != {boot.strip()}")
    time.sleep(10)
    installed(old)
    # After agos-check has started both programs.
    keeps_own()


def gives_way(firmware):
    """An agOS without a network cannot be reached. The installer must be back after two starts, and the same command installs again.
    Also, the downloads of the old Linux arrive broken in the memory. Then the installer gets them itself."""
    with vm(f"{firmware}-way-back", firmware, disk(firmware, "way-back")) as machine:
        wait_for("user", 300)
        ssh("user", NO_GOAT)
        ssh("user", "sudo bash -s", other_byte("early.nar"))
        old = identity()
        command = Command("--erase", SERIAL[firmware], log=f"{firmware}-way-back")
        command.erasing(1800)
        assert "No good download from the old Linux is here" in command.text(), command.text()
        machine.cable(False)
        started = time.monotonic()
        while machine.console.read_text(errors="replace").count("agOS installer: in memory") < 2:
            time.sleep(5)
            assert time.monotonic() - started < 2400, "the installer did not come back"
        print(f"--    {firmware}: the installer is back {time.monotonic() - started:.0f} s after the erase")
        command.kill()
        machine.cable(True)
        wait_for("root", 200, "test -e /etc/agos-installer.json")
        Command(log=f"{firmware}-way-back").end(300, "so the installer is back")
        text = Command("--erase", SERIAL[firmware], log=f"{firmware}-way-back").end(2700)
        assert "runs agOS: ssh agent@studio" in text, text
        installed(old)


# The first tool that runs only after the erase.
BREAK = """printf '#!/bin/sh\necho the tool says no >&2\nexit 1\n' >/tmp/no && chmod 755 /tmp/no
tool=$(grep -om1 '/nix/store/[^:"]*-nixos-install/bin' $(readlink -f $(command -v agos-install-system)))/nixos-install
"""


def goes_on(firmware):
    """The install fails after the erase. Somebody logs in and takes the cause away, and the same command goes on. In
    the middle of it, the power goes away, or the machine hangs. Then the installer on the new disk answers."""
    name = f"{firmware}-goes-on"
    again = lambda: Command("--erase", SERIAL[firmware], log=name)  # noqa: E731
    with vm(name, firmware, disk(firmware, name)) as machine:
        wait_for("user", 300)
        ssh("user", NO_GOAT)
        old = identity()
        command = again()
        command.until("Copy the files that come first", 1800)
        ssh("root", BREAK + "mount --bind /tmp/no $tool")
        said = command.end(900, "the install failed: the tool says no")
        assert "also comes back after a restart" in said, said
        window = re.findall(r"could start nothing for (\d+) s", ssh("root", "cat /.agos-remote/log"))
        print(f"--    {name}: the disk could start nothing for {' and '.join(window)} s")
        # The way back is on the disk then, so it does not erase it again by itself.
        assert len(window) == 1 and int(window[0]) <= 120, f"one install, with at most 120 s: {window}"
        # Before the erase and after it, a laptop with a closed lid does not sleep.
        login = "org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager"
        asleep = ssh("root", f"busctl call {login} CanSuspend; busctl get-property {login} HandleLidSwitch").split()
        assert asleep[1] in ('"na"', '"no"') and asleep[3] == '"ignore"', asleep
        ssh("root", BREAK + "umount $tool")
        command = again()
        command.until("  packages", 900)
        started = time.monotonic()
        if firmware == "bios":
            machine.ask("system_reset")
        else:
            hangs(machine)
        time.sleep(15)
        wait_for("root", 400, "grep -q agos.recovery /proc/cmdline")
        print(f"--    {name}: somebody can log in again {time.monotonic() - started:.0f} s after the {'power cut' if firmware == 'bios' else 'hang'}")
        command.end(900, "It has restarted during the install")
        text = again().end(2700)
        assert "runs agOS: ssh agent@studio" in text, text
        installed(old)


def new_config(firmware):
    """A config with a service that ends at once, so agos-check fails."""
    out = WORK / "own"
    shutil.rmtree(out, ignore_errors=True)
    answers = dict(version=1, name="studio", disk=f"/dev/disk/by-id/ata-QEMU_HARDDISK_{SERIAL['bios']}", timezone="Asia/Ho_Chi_Minh",
                   ssh_keys=[KEY.with_suffix(".pub").read_text().strip()], bundle=["ssh", "git"], old_user="user")  # fmt: skip
    (WORK / "answers.json").write_text(json.dumps(answers))
    run(sys.executable, "-B", ROOT / "installer/config.py", WORK / "answers.json", firmware, out)
    machines = out / "config/machines.blood"
    text = machines.read_text()
    assert "services: []" in text, text
    # The service has its package, and the machine does not.
    machines.write_text(text.replace("services: []", f"services: [tailscale(), {BROKEN}]"))
    return out / "config"


BROKEN = 'Service { name: "broken", run: "exit 1" }'
MORE = 'parts: [sysctl("vm.swappiness", "10"), folder("/srv/new")]'


def has_more():
    """What MORE asks for is live, and not only in a file."""
    found = ssh("agent", "cat /proc/sys/vm/swappiness; stat -c '%U %a' /srv/new 2>&1", check=False).splitlines()
    assert found == ["10", "agent 755"], f"the kernel setting or the folder of the config is not there: {found}"


def new_boot(user, seconds, before):
    wait_for(user, seconds, f"test $(cat /proc/sys/kernel/random/boot_id) != {before.strip()}")


def stays(firmware):
    """Somebody can reach this agOS, but agos-check fails. Nothing takes it away: no short starts, and no other install. Then
    its network goes away while it runs. By itself, the installer comes back, and says what is new on the disk.
    The machine is in a tailnet, and its config gives nobody the program tailscale."""
    name, boot_id = f"{firmware}-stays", "cat /proc/sys/kernel/random/boot_id"
    with tailnet(), vm(name, firmware, disk(firmware, name)) as machine:
        wait_for("user", 300)
        ssh("user", NO_GOAT)
        sign_in()
        said = Command("--erase", SERIAL[firmware], "--config", new_config(firmware), log=name).end(3000, "agOS answers, but it has not confirmed itself")
        assert "broken" in said, said
        assert ssh("agent", "type -P tailscale jq; sudo test -e /.agos-remote/tailnet && echo tailnet").split() == ["tailnet"], "the config has the program itself"
        ssh("agent", "echo made in agOS >~/new-work && sync")
        starts = lambda: machine.console.read_text(errors="replace").count(STARTED)  # noqa: E731
        before = starts()
        machine.cable(False)
        for _ in range(3):
            machine.ask("system_reset")
            time.sleep(40)
        machine.cable(True)
        wait_for("agent", 200)
        # A kernel with a problem. Nobody has confirmed this system yet, so the watchdog runs too.
        waits = ssh("agent", "systemctl show --property=RuntimeWatchdogUSec --value; cat /proc/cmdline")
        assert waits.startswith("1min\n"), f"the watchdog of an agOS that is not confirmed waits for {waits}"
        # A new base would write a boot menu without the installer.
        updates = ssh("agent", "sudo systemctl start agos-update; systemctl show -P ConditionResult agos-update").strip()
        assert updates == "no", f"an agOS that is not confirmed updates itself: {updates}"
        boot = ssh("agent", boot_id)
        ssh("agent", "sudo sh -c 'echo c >/proc/sysrq-trigger'", check=False)
        new_boot("agent", 200, boot)
        assert starts() == before, "the installer has started"
        # confirm.sh has seen that somebody can reach this start, and does nothing more.
        wait_for("agent", 400, "test -e /run/agos-reached && ! systemctl is-active -q agos-confirm && test $(systemctl show -P ActiveState agos-confirm) != activating")
        assert ssh("agent", "systemctl is-active agos-way-in", check=False).strip() == "active", "nobody looks whether this machine can be reached"
        machine.cable(False)
        started = time.monotonic()
        while starts() == before:
            time.sleep(5)
            assert time.monotonic() - started < 1500, "the installer did not come back"
        print(f"--    {name}: the installer is back {time.monotonic() - started:.0f} s after the network went away, by itself")
        machine.cable(True)
        wait_for("root", 200, "test -e /etc/agos-installer.json")
        said = Command("--erase", SERIAL[firmware], log=name).end(300, "Nothing was erased")
        assert re.search(r" 1  ~/new-work$", said, re.M) and "--start-agos" in said, said
        # That agOS still has its problem.
        Command("--start-agos", log=name).end(900, "agOS answers, but it has not confirmed itself")
        assert ssh("agent", "cat ~/new-work").strip() == "made in agOS", "the new work is gone"
        said = ssh("agent", "sudo journalctl -u agos-way-in -u agos-confirm -o cat")
        for words in ("Restarting, because nobody can get in: there is no network", "Nobody could reach this machine for the second time"):
            assert words in said, f"{words!r} is not in the journal:\n{said}"
        # Somebody takes the cause away, and then it is an agOS as every other one. The same change has files in /etc too.
        ssh("agent", f"cd ~/agos/config && sed -i 's|, {BROKEN}||; s|^ *services: .*|&\\n        {MORE}|' machines.blood && agos apply", seconds=900)
        has_more()
        ssh("agent", "sudo systemctl restart agos-confirm", seconds=400)
        text = Command(log=name).end(300)
        assert "runs agOS: ssh agent@studio" in text, text
        boot = ssh("agent", boot_id)
        ssh("agent", "sudo systemctl reboot", check=False)
        time.sleep(5)
        new_boot("agent", 200, boot)
        assert "systemd.watchdog_sec" not in ssh("agent", "cat /proc/cmdline"), "it still starts as an agOS that is not confirmed"
        has_more()
        assert ssh("agent", "cat ~/new-work").strip() == "made in agOS", "the new work is gone"


PARTS = {
    "bios-plan": lambda: looks("bios"), "uefi-plan": lambda: looks("uefi"),
    "bios-install": bios_install, "uefi-install": uefi_install,
    "killed": killed, "check-fails": check_fails, "no-network": no_network, "hang": hang, "broken-image": broken_image, "little-memory": little_memory,
    "broken-kernel": broken_kernel, "unclean": unclean,
    "bios-goes-on": lambda: goes_on("bios"), "uefi-goes-on": lambda: goes_on("uefi"), "bios-stays": lambda: stays("bios"), "uefi-stays": lambda: stays("uefi"),
    "bios-way-back": lambda: gives_way("bios"), "uefi-way-back": lambda: gives_way("uefi"),
}  # fmt: skip


def prepare():
    WORK.mkdir(parents=True, exist_ok=True)
    LOGS.mkdir(parents=True, exist_ok=True)
    if not KEY.exists():
        run(TOOLS / "bin/ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "test", "-f", KEY)
    # Before any other ssh, also for installer/remote. It cannot leave this computer.
    (WORK / "bin").mkdir(exist_ok=True)
    (WORK / "ssh_config").write_text(SSH_CONFIG)
    (WORK / "connect").write_text(CONNECT)
    (WORK / "connect").chmod(0o755)
    (WORK / "bin/ssh").write_text(f'#!/bin/sh\nexec {TOOLS}/bin/ssh -F {WORK}/ssh_config "$@"\n')
    (WORK / "bin/ssh").chmod(0o755)
    os.environ["PATH"] = f"{WORK}/bin:{TOOLS}/bin:{os.environ['PATH']}"
    elsewhere = subprocess.run(["ssh", "-o", "BatchMode=yes", "root@example.org", "true"], capture_output=True)
    assert elsewhere.returncode == 255, "the ssh of this test can reach another computer"


def main():
    prepare()
    chosen = os.environ.get("AGOS_PARTS", "").split() or list(PARTS)
    if chosen == ["none"]:
        chosen = []
    code = run(ROOT / "dev/goals", "code", capture_output=True).stdout.strip()
    image = Path(os.environ["AGOS_REMOTE_SYSTEM"]).name
    failed = 0
    for name in chosen:
        start = time.monotonic()
        try:
            PARTS[name]()
            ok = True
        except (AssertionError, OSError, subprocess.SubprocessError, ValueError) as error:
            ok = False
            failed += 1
            print(f"      {type(error).__name__}: {error}".replace("\n", "\n      "))
        parts.note(LOGS, code, image, name, ok)
        print(f"{'ok  ' if ok else 'FAIL'} -     remote: {name} ({time.monotonic() - start:.0f} s)", flush=True)
    passed = parts.passed(LOGS, code, image)
    missing = [name for name in PARTS if name not in passed]
    if missing:
        print(f"-- not passed yet for the code {code}: {' '.join(missing)}")
    if not missing or len(chosen) in (0, len(PARTS)):

        def proves(criterion, *names):
            print("ok  " if passed.issuperset(names) else "FAIL", criterion, flush=True)

        proves("S10.5 agos-over-ssh-and-a-way-back", *PARTS)
        proves("S10.6 same-machine-after-15-minutes", "bios-plan", "uefi-plan", "bios-install", "uefi-install")
    sys.exit(bool(failed or (not chosen and missing)))


main()
