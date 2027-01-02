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
ROOT_IMAGE = "/iso/agos-root.sfs"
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


class Changed(Failed):
    """These are not the disks that somebody has agreed to."""


def firmware():
    return "uefi" if os.path.isdir("/sys/firmware/efi") else "bios"


def run(*command, text=None):
    done = subprocess.run(command, input=text, capture_output=True, text=True, errors="replace")
    if done.returncode:
        raise Failed(f"{os.path.basename(command[0])}: {(done.stderr or done.stdout).strip() or done.returncode}")
    return done.stdout


def parts_of(device):
    out = json.loads(run("lsblk", "--json", "--output", "NAME,PATH,PARTLABEL", device))["blockdevices"]
    return {p["partlabel"]: p["path"] for p in out[0].get("children", []) if p.get("partlabel")}


def unmount():
    if subprocess.run(["findmnt", ROOT], capture_output=True).returncode == 0:
        run("umount", "--recursive", ROOT)


def look_once_more(shown, seen=None):
    """A name such as /dev/sda can belong to another disk by now, and a disk can have new partitions. So this
    is the disk that was shown, with nothing new on it, it is inside this computer, and nothing uses it. Or
    nothing is erased. `seen` has all the disks that were shown: another one also needs a new question."""
    found = disks.scan()
    inside = disks.internal(found)
    now = next((d for d in inside if d["path"] == shown["path"]), None)
    if not now or any(now[key] != shown[key] for key in ("serial", "model", "size", "identity", "mark")):
        raise Changed(f"{shown['path']} is not the same {shown['model']}, {shown['size']}, any more. Nothing was erased")
    if seen is not None and disks.changed(seen, inside):
        raise Changed("The disks of this computer have changed. Nothing was erased")
    if others := disks.same_labels(now["device"], found):
        raise Failed(f"{disks.also_has_agos(others[0])}. Nothing was erased")
    raw = next(d for d in found if d["path"] == now["device"])
    if holder := disks.in_use(raw):
        raise Failed(f"{holder}. Nothing was erased")
    return raw


def check_root_image():
    """Verify the stick's boot integrity check did not fail before erasing any disk."""
    verify = subprocess.run(
        ["systemctl", "show", "-P", "Result", "agos-root-image-verify.service"],
        capture_output=True, text=True,
    )
    if verify.returncode == 0 and verify.stdout.strip() not in ("", "success"):
        raise Failed("the USB stick root image failed integrity verification. Re-flash the stick")


def stream_root_image(part, progress, log):
    """Omarchy-style fast install: stream the pre-built XFS root image onto `part` in parallel,
    assign a fresh UUID, mount, and expand XFS to fill the entire partition."""
    # Stop background warm-up and boot verify so nothing competes for USB reads while streaming
    # (pages already read stay hot in RAM, and agos-image-write verifies every block's XXH64).
    subprocess.run(["systemctl", "stop", "agos-cache-warm.service", "agos-root-image-verify.service"], capture_output=True)
    with subprocess.Popen(
        ["agos-image-write", "write", ROOT_IMAGE, part],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
    ) as writer:
        last = ""
        for line in writer.stdout:
            line = line.rstrip()
            word, _, rest = line.partition(" ")
            if word == "progress" and rest.split(" ")[0].isdigit():
                percent, _, text = rest.partition(" ")
                if progress:
                    # Map 0..100 of image write into 5..75% of overall install progress.
                    progress(5 + int(percent) * 70 // 100, text)
            elif line:
                last = line
                if log:
                    log(line)
    if writer.returncode:
        raise Failed(last or f"agos-image-write ended with {writer.returncode}")
    # Fresh unique UUID so no two machines installed from this stick ever share one.
    run("xfs_admin", "-U", "generate", part)


def prepare(shown, kind, step, seen=None, before_erase=lambda: None, progress=None, log=None):
    """`shown` is one of disks.internal(), as somebody has seen it. Nothing but this disk is ever written, and nothing before `before_erase`."""
    step("Erase the disk")
    unmount()
    disk = look_once_more(shown, seen)
    use_image = os.path.isfile(ROOT_IMAGE)
    if use_image:
        check_root_image()
    device = os.path.realpath(disk["path"])
    before_erase()
    # The partitions first: a new file system at the same place would find the old one.
    for path in [*(p["path"] for p in disk.get("children") or []), device]:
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
    if use_image:
        step("Write agOS image")
        stream_root_image(parts["agos-new"], progress, log)
    else:
        step("Make the file systems")
        run("mkfs.xfs", "-q", "-f", "-L", "agos-root", parts["agos-new"])
    if kind == "uefi":
        run("mkfs.vfat", "-F", "32", "-n", "AGOS-BOOT", parts["agos-boot"])
    else:
        run("mkfs.ext4", "-q", "-F", "-L", "agos-boot", parts["agos-boot"])
    run("udevadm", "settle")
    os.makedirs(ROOT, exist_ok=True)
    run("mount", parts["agos-new"], ROOT)
    if use_image:
        run("xfs_growfs", ROOT)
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


def boot_from_disk_next(device, old_parts):
    """`old_parts` are the IDs of the partitions that this disk had: only their entries go. The disk comes first in the list of the firmware, and the next start uses it also when the stick is
    still there. A firmware that forgets this finds /EFI/BOOT/BOOTX64.EFI by itself."""
    for number, part in re.findall(r"^Boot([0-9A-F]{4})\*? agOS\t.*?HD\(\d+,GPT,([0-9A-Fa-f-]+)", run("efibootmgr", "--verbose"), re.M):
        if part.lower() not in old_parts:
            continue
        run("efibootmgr", "--quiet", "--bootnum", number, "--delete-bootnum")
    loader = r"\EFI\BOOT\BOOTX64.EFI"
    out = run("efibootmgr", "--create", "--disk", device, "--part", "1", "--label", "agOS", "--loader", loader)
    # The new one is the first in the order.
    number = re.search(r"^BootOrder: ([0-9A-F]{4})", out, re.M)[1]
    run("efibootmgr", "--quiet", "--bootnext", number)
    return True


def install(answers, secrets, shown, step, progress, log, seen=None, check_downloads=lambda ids: None, config=None, more=None, before_erase=lambda: None,
            begun=lambda device: None):  # fmt: skip
    """All of it, on the disk that the page has shown, see prepare(). `step` gets the name of each step, `progress` a percentage and a text, `log` each line.
    An install over SSH has a `config` that is checked already, and no answers. `begun` gets the empty disk, and `more` adds its files at the end."""
    kind = firmware()
    with tempfile.TemporaryDirectory(prefix="agos-config-") as work:
        if not config:
            # Before anything is erased.
            step("Check the configuration")
            pathlib.Path(f"{work}/answers.json").write_text(json.dumps(answers))
            log(run(sys.executable, f"{TOOLS}/config.py", f"{work}/answers.json", kind, f"{work}/agos", "--schema", f"{TOOLS}/schema"))
            config = f"{work}/agos/config"
            # Says all that is wrong at once, such as an unknown time zone or package.
            run("agos-install-system", "--check", config)
            if wifi := secrets.get("wifi"):
                net.psk_file(wifi["ssid"], wifi.get("password", ""))
            step("Look for the downloads")
            check_downloads(answers["bundle"])
        device = prepare(shown, kind, step, seen, before_erase, progress, log)
        begun(device)
        write_secrets(secrets, answers["bundle"] if answers else [])
        with subprocess.Popen(
            ["agos-install-system", ROOT, config],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
        ) as program:
            last = ""
            for line in program.stdout:
                line = line.rstrip()
                word, _, rest = line.partition(" ")
                if word == "step":
                    step(rest)
                    continue
                log(line)
                if word == "progress" and rest.split(" ")[0].isdigit():
                    percent, _, text = rest.partition(" ")
                    progress(min(int(percent), 100), text)
                elif line:
                    last = line
        if program.returncode:
            raise Failed(last or f"agos-install-system ended with {program.returncode}")
    if more:
        more()
    step("Finish the disk")
    run("sync", "-f", ROOT)
    unmount()
    run("sfdisk", "--part-label", device, "2" if kind == "uefi" else "3", "agos-root")
    run("udevadm", "settle")
    os.sync()
    return kind == "uefi" and with_note(lambda: boot_from_disk_next(device, shown.get("partuuids", [])), log)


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


def restart_when_pulled(names, left, stopped):
    """Restarts when one of these disks is gone, or when no time is left. `left` gives the seconds, or None
    for no limit."""
    libc = lock_in_memory()
    while all(os.path.exists(f"/sys/block/{name}") for name in names) and ((seconds := left()) is None or seconds > 0):
        if stopped():
            return
        time.sleep(0.2)
    restart(libc)


def restart(libc):
    """Not "systemctl reboot": its files are on the stick. Nothing is mounted for writing any more."""
    os.sync()
    libc.reboot(0x01234567)
