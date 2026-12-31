"""Erases one disk and puts agOS on it. Each step says its name, so that a person sees where it is."""

import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time

import disks
import net

ROOT = "/mnt/agos"
TOOLS = os.environ.get("AGOS_INSTALLER", "")  # the folder of the configuration tools
# The partition agos-new gets the name agos-root in the last step. So an install that was cut off is not
# taken for a machine that has agOS.
GPT = {
    "uefi": "label: gpt\nsize=1GiB, type=U, name=agos-boot\ntype=L, name=agos-new\n",
    # GRUB keeps a part of itself in the first one.
    "bios": "label: gpt\nsize=1MiB, type=21686148-6449-6E6F-744E-656564454649, name=agos-grub\n"
    "size=1GiB, type=L, name=agos-boot\ntype=L, name=agos-new\n",
}


class Failed(Exception):
    pass


def firmware():
    return "uefi" if os.path.isdir("/sys/firmware/efi") else "bios"


def run(*command, text=None):
    done = subprocess.run(command, input=text, capture_output=True, text=True, errors="replace")
    if done.returncode:
        raise Failed(f"{os.path.basename(command[0])}: {(done.stderr or done.stdout).strip() or done.returncode}")
    return done.stdout


def parts_of(device):
    out = json.loads(run("lsblk", "--json", "--output", "PATH,PARTLABEL,TYPE", device))["blockdevices"]
    return {p["partlabel"]: p["path"] for p in out[0].get("children", []) if p.get("partlabel")}


def unmount():
    if subprocess.run(["findmnt", ROOT], capture_output=True).returncode == 0:
        run("umount", "--recursive", ROOT)


def look_once_more(shown):
    """A name such as /dev/sda can belong to another disk by now. So this is the disk that was shown, it is
    inside this computer, and it is not the stick, or nothing is erased. Also returns the partitions of
    other disks that must lose their label."""
    found = disks.scan()
    now = next((d for d in disks.internal(found) if d["path"] == shown["path"]), None)
    if not now or any(now[key] != shown[key] for key in ("serial", "model", "size")):
        raise Failed(f"{shown['path']} is not {shown['model']}, {shown['size']}, any more. Nothing was erased")
    others, left_over = disks.same_labels(now["device"], found)
    if others:
        raise Failed(f"{disks.also_has_agos(others[0])}. Nothing was erased")
    return now["device"], left_over


def prepare(shown, kind, step):
    step("Erase the disk")
    device, left_over = look_once_more(shown)
    unmount()
    for path in left_over:
        run("wipefs", "--all", "--force", path)
    old = [p["path"] for p in json.loads(run("lsblk", "--json", "--output", "PATH", "--list", device))["blockdevices"]]
    # The partitions first: a new file system at the same place would find the old one.
    for path in reversed(old):
        run("wipefs", "--all", "--force", path)
    run("sfdisk", "--wipe", "always", "--wipe-partitions", "always", device, text=GPT[kind])
    if kind == "bios":
        # Some old computers start only from a disk with an active partition.
        with open(device, "r+b") as disk:
            disk.seek(446)
            disk.write(b"\x80")
            os.fsync(disk.fileno())
    run("udevadm", "settle")
    parts = parts_of(device)
    step("Make the file systems")
    run("mkfs.xfs", "-q", "-f", "-L", "agos-root", parts["agos-new"])
    if kind == "uefi":
        run("mkfs.vfat", "-F", "32", "-n", "AGOS-BOOT", parts["agos-boot"])
    else:
        run("mkfs.ext4", "-q", "-F", "-L", "agos-boot", parts["agos-boot"])
    run("udevadm", "settle")
    os.makedirs(ROOT, exist_ok=True)
    run("mount", parts["agos-new"], ROOT)
    os.makedirs(f"{ROOT}/boot", exist_ok=True)
    run("mount", *(["-o", "umask=0077"] if kind == "uefi" else []), parts["agos-boot"], f"{ROOT}/boot")
    return device


def write_secrets(secrets, bundle):
    """Only on the disk of the machine: not in the Nix store, and not in the configuration."""
    wifi = secrets.get("wifi")
    if wifi:
        net.write_wifi(f"{ROOT}/var/lib/iwd", wifi["ssid"], wifi.get("password", ""))
    if secrets.get("tailscale_key") and "tailscale" in bundle:
        folder = f"{ROOT}/var/lib/tailscale"
        os.makedirs(folder, mode=0o700, exist_ok=True)
        fd = os.open(f"{folder}/authkey", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as file:
            file.write(secrets["tailscale_key"].strip() + "\n")


def boot_from_disk_next(device):
    """The disk comes first in the list of the firmware, and the next start uses it also when the stick is
    still there. A firmware that forgets this finds /EFI/BOOT/BOOTX64.EFI by itself."""
    for number in re.findall(r"^Boot([0-9A-F]{4})\*? agOS\b", run("efibootmgr"), re.M):
        run("efibootmgr", "--quiet", "--bootnum", number, "--delete-bootnum")
    loader = r"\EFI\BOOT\BOOTX64.EFI"
    out = run("efibootmgr", "--create", "--disk", device, "--part", "1", "--label", "agOS", "--loader", loader)
    number = re.search(r"^Boot([0-9A-F]{4})\*? agOS\b", out, re.M)[1]
    run("efibootmgr", "--quiet", "--bootnext", number)
    return True


def install(answers, secrets, shown, step, progress, log):
    """All of it, on the disk that the page has shown. `step` gets the name of each step, `progress` a percentage and a text, `log` each line."""
    kind = firmware()
    with tempfile.TemporaryDirectory(prefix="agos-config-") as work:
        # Before anything is erased.
        step("Check the configuration")
        pathlib.Path(f"{work}/answers.json").write_text(json.dumps(answers))
        log(run(sys.executable, f"{TOOLS}/config.py", f"{work}/answers.json", kind, f"{work}/agos", "--schema", f"{TOOLS}/schema"))
        device = prepare(shown, kind, step)
        write_secrets(secrets, answers["bundle"])
        with subprocess.Popen(
            ["agos-install-system", ROOT, f"{work}/agos/config"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        ) as program:
            last = ""
            for line in program.stdout:
                line = line.rstrip()
                log(line)
                word, _, rest = line.partition(" ")
                if word == "step":
                    step(rest)
                elif word == "progress" and rest.split(" ")[0].isdigit():
                    percent, _, text = rest.partition(" ")
                    progress(min(int(percent), 100), text)
                elif line:
                    last = line
        if program.returncode:
            raise Failed(last or f"agos-install-system ended with {program.returncode}")
    step("Finish the disk")
    run("sync", "-f", ROOT)
    unmount()
    run("sfdisk", "--part-label", device, "2" if kind == "uefi" else "3", "agos-root")
    run("udevadm", "settle")
    os.sync()
    return kind == "uefi" and with_note(lambda: boot_from_disk_next(device), log)


def with_note(function, log):
    """The machine is ready. A firmware that refuses a setting is no reason to call that a failure."""
    try:
        return function()
    except Failed as error:
        log(f"The firmware did not take the start entry: {error}")
        return False


def lock_in_memory():
    """Without its stick, this system cannot read its own files any more. So what restarts it must be in
    memory before."""
    import ctypes

    libc = ctypes.CDLL(None, use_errno=True)
    libc.mlockall(1)
    return libc


def restart_when_pulled(disk, left, stopped):
    """Restarts when the stick is gone, or when no time is left. `left` gives the seconds, or None for no
    limit."""
    libc = lock_in_memory()
    here = f"/sys/block/{disk}"
    while os.path.exists(here) and ((seconds := left()) is None or seconds > 0):
        if stopped():
            return
        time.sleep(0.2)
    restart(libc)


def restart(libc):
    """Not "systemctl reboot": its files are on the stick. Nothing is mounted for writing any more."""
    os.sync()
    libc.reboot(0x01234567)
