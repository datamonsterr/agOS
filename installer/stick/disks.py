"""Which disk an install may use, and what is on it. Nothing here writes to a disk."""

import json
import os
import re
import subprocess

GB = 1000**3
# The base system, the tools and room to work.
SMALLEST = 20 * GB
STICK_LABELS = {"AGOS-INSTALL", "AGOS-STICK"}
# A machine finds its own partitions by these, so only one disk in it may have them.
AGOS_LABELS = {"agos-root", "agos-boot", "AGOS-BOOT"}
COLUMNS = "NAME,PATH,TYPE,SIZE,MODEL,VENDOR,SERIAL,TRAN,RM,RO,FSTYPE,LABEL,PARTLABEL,PARTTYPENAME,PTTYPE,MOUNTPOINTS"
# Names of file systems, for the owner of the disk.
SYSTEMS = {
    "BitLocker": "Windows",
    "apfs": "macOS",
    "hfsplus": "macOS",
    "crypto_LUKS": "encrypted data",
    "LVM2_member": "Linux",
    "btrfs": "Linux",
    "ext2": "Linux",
    "ext3": "Linux",
    "ext4": "Linux",
    "xfs": "Linux",
    "zfs_member": "a ZFS pool",
}
RAID = {"isw_raid_member", "linux_raid_member", "ddf_raid_member"}


def family(disk):
    """The disk and all that is in it: partitions, and what is made of them."""
    found, todo = [], [disk]
    while todo:
        one = todo.pop(0)
        found.append(one)
        todo += one.get("children") or []
    return found


def is_stick(disk):
    return any(d.get("label") in STICK_LABELS or "/iso" in (d.get("mountpoints") or []) for d in family(disk))


def is_internal(disk):
    """Not a stick, a card or a USB disk: these belong to another machine."""
    return (
        disk["type"] == "disk"
        and disk.get("tran") != "usb"
        and not disk.get("rm")
        and not disk.get("ro")
        and disk.get("card") != "SD"
        and disk["size"] > 0
        and not re.match(r"(loop|zram|ram|sr|fd|nbd|md|dm-|mtdblock)|mmcblk\d+(boot|rpmb)", disk["name"])
    )


def is_unfinished(disk):
    """An install that was cut off. A person or the rules allowed to erase this disk, and nothing else came.
    The installer gives the partition its last name in the last step."""
    return any(d.get("partlabel") == "agos-new" for d in family(disk))


def agos_parts(disk):
    return [d["path"] for d in family(disk) if d.get("label") in AGOS_LABELS]


def has_agos(disk):
    return bool(agos_parts(disk)) and not is_unfinished(disk)


def same_labels(device, disks):
    """With the labels of agOS on two disks, a machine can start from the wrong one. So this finds the other
    disks that have them, and the partitions of installs that were cut off, which may lose them."""
    others = [d for d in disks if d["path"] != device and d["type"] == "disk" and not is_stick(d) and agos_parts(d)]
    left_over = [d for d in others if is_internal(d) and is_unfinished(d)]
    return [describe(d) for d in others if d not in left_over], [p for d in left_over for p in agos_parts(d)]


def also_has_agos(other):
    return f"{other['model']}, {other['size']}, has agOS too, and this computer could start from the wrong disk. Take that disk out, or install on it"


def content(disk):
    """What an owner would miss, in a few words, or None for an empty disk."""
    if has_agos(disk):
        return "agOS"
    if is_unfinished(disk):
        return None
    parts = family(disk)
    kinds = [d.get("fstype") for d in parts]
    if RAID & set(kinds):
        return "a part of a RAID"
    systems = []
    for d in parts:
        name = SYSTEMS.get(d.get("fstype"))
        if d.get("parttypename") in ("Microsoft reserved", "Windows recovery environment"):
            name = "Windows"
        if name and name not in systems:
            systems.append(name)
    partitions = len(parts) - 1
    if not systems and not partitions and not kinds[0]:
        # Some programs that encrypt a whole disk leave no name on it, and neither does a deleted partition.
        return "data that no program here knows" if disk.get("written") else None
    if not systems:
        known = sorted({k for k in kinds if k and k != "swap"})
        systems = [f"files ({', '.join(known)})" if known else "partitions that no program here knows"]
    count = f", {partitions} partition{'s' if partitions != 1 else ''}" if partitions else ""
    return " and ".join(systems) + count


def size_name(size):
    return f"{size / 1000 / GB:.1f} TB" if size >= 1000 * GB else f"{round(size / GB)} GB"


def describe(disk):
    name = " ".join(p for p in ((disk.get("vendor") or "").strip(), (disk.get("model") or "").strip()) if p and p != "ATA")
    return {
        "path": disk.get("id") or disk["path"],
        "device": disk["path"],
        "model": re.sub(r"[\s_]+", " ", name) or "Disk without a name",
        "serial": (disk.get("serial") or "").strip(),
        "size": size_name(disk["size"]),
        "content": content(disk),
        "agos": has_agos(disk),
        "too_small": disk["size"] < SMALLEST,
    }


def internal(disks):
    return [describe(d) for d in disks if is_internal(d) and not is_stick(d)]


def plan(found, erase_without_asking=False):
    """What a stick with a saved configuration does here, from the list of internal(). It erases by itself
    only when there is nothing to lose, or when the owner has said so for machines with one disk."""
    if any(d["agos"] for d in found):
        return {"do": "nothing", "why": "agos"}
    usable = [d for d in found if not d["too_small"]]
    if not usable:
        return {"do": "nothing", "why": "no-disk"}
    # Also one that is too small counts here: a person must see that there are two.
    if len(found) == 1 and not found[0]["content"]:
        return {"do": "start", "disk": found[0], "seconds": 10}
    if len(found) == 1 and erase_without_asking:
        return {"do": "start", "disk": found[0], "seconds": 30}
    return {"do": "ask"}


def raid_hides_disks(pci_classes):
    """Some firmware shows disks only to its own RAID driver. 0x0104 is a RAID controller."""
    return any(c.startswith("0x0104") for c in pci_classes)


# From here on, it reads the machine.


def read(path, default=""):
    try:
        with open(path) as file:
            return file.read().strip()
    except OSError:
        return default


def pci_classes():
    folder = "/sys/bus/pci/devices"
    return [read(f"{folder}/{d}/class") for d in os.listdir(folder)] if os.path.isdir(folder) else []


def is_written(path, size, places=64, length=65536):
    """Looks at places all over the disk, but not at its first and last MB: a new list of partitions without
    any partition is there."""
    first, last = 1 << 20, size - (1 << 20) - length
    if last <= first:
        return True
    try:
        with open(path, "rb", buffering=0) as file:
            for i in range(places):
                file.seek((first + (last - first) * i // (places - 1)) // 4096 * 4096)
                if any(file.read(length)):
                    return True
    except OSError:
        # A disk that cannot be read is not one to erase without a question.
        return True
    return False


def stable_names():
    """The names that stay the same after a restart, by device. The most readable one."""
    names = {}
    folder = "/dev/disk/by-id"
    for name in sorted(os.listdir(folder), reverse=True) if os.path.isdir(folder) else []:
        device = os.path.realpath(f"{folder}/{name}")
        if device not in names or names[device].split("/")[-1].startswith(("wwn-", "nvme-eui.", "nvme-nvme.")):
            names[device] = f"{folder}/{name}"
    return names


def scan():
    out = subprocess.run(["lsblk", "--json", "--bytes", "--output", COLUMNS], capture_output=True, text=True, check=True)
    disks = json.loads(out.stdout)["blockdevices"]
    names = stable_names()
    for disk in disks:
        disk["id"] = names.get(disk["path"])
        disk["card"] = read(f"/sys/block/{disk['name']}/device/type")
        if is_internal(disk) and not disk.get("children") and not disk.get("fstype"):
            disk["written"] = is_written(disk["path"], disk["size"])
    return disks
