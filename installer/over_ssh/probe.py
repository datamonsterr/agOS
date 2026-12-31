"""Sent to the old Linux on stdin, together with files.py and the text of files.tsv. Read only."""

import json
import os
from pathlib import Path
import pwd
import re
import shutil
import subprocess


def output(*command):
    return subprocess.run(command, check=True, capture_output=True, text=True, timeout=30).stdout.strip()


def read(path):
    try:
        return Path(path).read_text().strip()
    except FileNotFoundError:
        return ""


def reset_once(cfg):
    # The stanza must clear next_entry AND write the result back. A comment about it is not enough.
    return bool(re.search(r'(?m)^\s*if \[ "\$\{?next_entry\}?" \];? then\s+'
                          r'set default=.*\n\s*set next_entry=(?:"")?\s+save_env next_entry\s*$', cfg))


def disks_for_root(problems):
    columns = "NAME,TYPE,SIZE,RM,RO,TRAN,FSTYPE,UUID,MOUNTPOINTS,PARTTYPE,SERIAL,LOG-SEC"
    disks = json.loads(output("lsblk", "-Jbp", "-o", columns))["blockdevices"]

    def family(disk):
        yield disk
        for child in disk.get("children", []):
            yield from family(child)

    def mounted(part):
        return [p for p in part.get("mountpoints") or [] if p and p.startswith("/")]

    root = [d for d in disks if any("/" in mounted(p) for p in family(d))]
    disk = root[0] if root else {}
    parts = list(family(disk))
    name = disk.get("name")
    by_id = sorted(str(p) for p in Path("/dev/disk/by-id").glob("*") if os.path.realpath(p) == name)
    by_id.sort(key=lambda p: Path(p).name.startswith(("wwn-", "nvme-eui.", "nvme-nvme.")))
    serial = (disk.get("serial") or "").strip()
    unique = sum((d.get("serial") or "").strip() == serial for d in disks) == 1
    source = next((p for p in parts if "/" in mounted(p)), {})
    boot = next((p for p in parts if "/boot" in mounted(p)), source)
    extras = []
    for part in parts:
        fs = part.get("fstype")
        if part is disk or part is source or fs in ("LVM2_member", "swap"):
            continue
        if not fs and part.get("parttype") == "21686148-6449-6e6f-744e-656564454649":
            continue
        if part.get("type") not in ("part", "lvm"):
            problems.append("unsupported array or device on the disk: " + part["name"])
            continue
        at = mounted(part)
        if len(at) > 1 or not part["uuid"] or fs not in ("ext4", "xfs", "vfat"):
            problems.append(f"cannot safely copy {part['name']} ({fs or 'unknown file system'})")
            continue
        extras.append(dict(uuid=part["uuid"], fs=fs, at=at[0] if at else "", size=part["size"], name=part["name"]))
    for d in disks:
        if d is not disk:
            for p in family(d):
                if any(at in ("/boot", "/boot/efi", "/home", "/var", "/usr") or at.startswith("/home/")
                       for at in mounted(p)):
                    problems.append("a required folder is on another disk: " + p["name"])
                if p.get("uuid") and any(p["uuid"] == q.get("uuid") for q in parts):
                    problems.append("a file system UUID is present on two disks")
    return dict(disk=by_id[0] if by_id else "", root_disks=len(root), size=disk.get("size", 0),
                serial=serial, unique=unique, sector=disk.get("log-sec", 0),
                safe_disk=disk.get("type") == "disk" and not disk["rm"] and not disk["ro"] and disk["tran"] != "usb",
                root_fs=source.get("fstype"), root_uuid=source.get("uuid"),
                boot_fs=boot.get("fstype"), boot_type=boot.get("type"), boot_uuid=boot.get("uuid"),
                encrypted=any(p.get("type") == "crypt" or p.get("fstype") in ("crypto_LUKS", "BitLocker")
                              for p in parts), filesystems=extras)


def keys_for(home, problems):
    keys = []
    for line in read(home / ".ssh/authorized_keys").splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split()
        if len(fields) < 2 or not fields[0].startswith(("ssh-", "ecdsa-", "sk-")):
            problems.append("an authorized key has options or a bad format; cannot transfer its restrictions")
        else:
            keys.append(" ".join(fields[:2]))
    return list(dict.fromkeys(keys))


def facts(user, rules):
    problems = []
    home = Path(pwd.getpwnam(user).pw_dir)
    if home.is_symlink() or str(home) != f"/home/{user}":
        problems.append("the old home must be a directory below /home")
    grub = Path("/boot/grub")
    cfg = read(grub / "grub.cfg")
    custom = grub / "custom.cfg"
    needed = ["grub-reboot", "grub-editenv", "grub-script-check", "grub-mkrelpath", "systemd-run", "systemctl"]
    usable = (all(shutil.which(c) for c in needed) and "custom.cfg" in cfg and
              (not custom.exists() or read(custom).startswith("# agOS one-shot\n")))
    if usable:
        old = output("grub-editenv", str(grub / "grubenv"), "list")
        if re.search(r"(?m)^next_entry=(?!agos-remote$).+", old):
            problems.append("another one-shot boot is pending")
    secure = list(Path("/sys/firmware/efi/efivars").glob("SecureBoot-*"))
    firmware = "uefi" if Path("/sys/firmware/efi").is_dir() else "bios"
    net = json.loads(output("ip", "-j", "-4", "route", "show", "default"))
    nic = net[0].get("dev", "") if net else ""
    addresses = json.loads(output("ip", "-j", "-4", "addr", "show", "dev", nic)) if nic else []
    dhcp = any(a.get("dynamic") for n in addresses for a in n["addr_info"]) or any(r.get("protocol") == "dhcp" for r in net)
    timezone = os.path.realpath("/etc/localtime").partition("/zoneinfo/")[2] or read("/etc/timezone")
    ts = Path("/var/lib/tailscale/tailscaled.state")
    tailnet = False
    if ts.exists():
        try:
            plain = json.loads(ts.read_bytes())
            if not isinstance(plain, dict):
                raise ValueError("unrecognized Tailscale state")
            if shutil.which("tailscale"):
                status = json.loads(output("tailscale", "status", "--json", "--peers=false"))
                tailnet = status["BackendState"] == "Running"
            if tailnet and "_machinekey" not in plain:
                problems.append("the tailnet login cannot be moved as a plain state file")
        except (ValueError, KeyError, subprocess.SubprocessError):
            problems.append("cannot verify the old Tailscale login")
    disks = disks_for_root(problems)
    summary = summarize(Path("/"), user, rules, disks["filesystems"]) if not problems else []
    return dict(disks, user=user, home=str(home), arch=os.uname().machine,
                mem=int(read("/proc/meminfo").splitlines()[0].split()[1]) // 1024,
                name=os.uname().nodename, timezone=timezone, firmware=firmware,
                secure_boot=any(f.read_bytes()[4:5] != b"\0" for f in secure),
                boot_free=shutil.disk_usage("/boot").free, root_free=shutil.disk_usage("/").free,
                grub=usable, resets=reset_once(cfg), nic=nic, wifi=Path("/sys/class/net", nic, "wireless").exists(),
                dhcp=dhcp, keys=keys_for(home, problems),
                host_key=" ".join(read("/etc/ssh/ssh_host_ed25519_key.pub").split()[:2]),
                goat2=(home / ".goat2").is_dir() or (home / ".local/share/goat2-host").is_dir(),
                t3code=(home / ".t3").is_dir(), orca=(home / ".config/orca").is_dir(),
                tailscale=ts.is_file(), tailnet=tailnet, summary=summary, problems=problems)

