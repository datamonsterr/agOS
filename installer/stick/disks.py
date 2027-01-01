"""Which disk an install may use, and what is on it. Nothing here writes to a disk."""

import concurrent.futures
import hashlib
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
COLUMNS = "NAME,PATH,TYPE,SIZE,MODEL,VENDOR,SERIAL,TRAN,ROTA,RM,RO,FSTYPE,LABEL,PARTLABEL,PARTTYPENAME,PTTYPE,PTUUID,PARTUUID,UUID,WWN,MOUNTPOINTS"
MIB = 1 << 20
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
FILE_SYSTEMS = {"vfat": "FAT", "exfat": "exFAT", "ntfs": "NTFS", "apfs": "APFS", "hfsplus": "HFS+", "crypto_LUKS": "encrypted", "LVM2_member": "LVM"}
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


def is_disk(disk):
    return (
        disk["type"] == "disk"
        and disk["size"] > 0
        and not re.match(r"(loop|zram|ram|sr|fd|nbd|md|dm-|mtdblock)|mmcblk\d+(boot|rpmb)", disk["name"])
    )


def is_removable(disk):
    """A stick, a card or a USB disk: these belong to another machine."""
    return disk.get("tran") == "usb" or bool(disk.get("rm")) or disk.get("card") == "SD"


def is_internal(disk):
    return is_disk(disk) and not is_removable(disk) and not disk.get("ro")


def is_unfinished(disk):
    """An install that was cut off. A person or the rules allowed to erase this disk, and nothing else came.
    The installer gives the last partition its name in the last step. It is only this when the disk has
    exactly what prepare() in install.py makes: one more partition, or free space, can be somebody's data."""
    parts = disk.get("children") or []
    names = [p.get("partlabel") for p in parts]
    if disk.get("pttype") != "gpt" or names not in (["agos-boot", "agos-new"], ["agos-grub", "agos-boot", "agos-new"]):
        return False
    *small, root = parts
    kinds = {
        "agos-grub": (MIB, {(None, None)}),
        "agos-boot": (1024 * MIB, {(None, None), ("vfat", None), ("vfat", "AGOS-BOOT"), ("ext4", None), ("ext4", "agos-boot")}),
    }
    return (
        all(p.get("type") == "part" and not p.get("children") for p in parts)
        and all(p["size"] == kinds[p["partlabel"]][0] and (p.get("fstype"), p.get("label")) in kinds[p["partlabel"]][1] for p in small)
        and (root.get("fstype"), root.get("label")) in {(None, None), ("xfs", None), ("xfs", "agos-root")}
        and disk["size"] - sum(p["size"] for p in parts) < 4 * MIB
    )


def agos_parts(disk):
    return [d["path"] for d in family(disk) if d.get("label") in AGOS_LABELS]


def has_agos(disk):
    return bool(agos_parts(disk)) and not is_unfinished(disk)


def same_labels(device, disks):
    """With the labels of agOS on two disks, a machine can start from the wrong one. So this finds the other
    disks that have them, also from an install that was cut off."""
    return [describe(d) for d in disks if d["path"] != device and d["type"] == "disk" and not is_stick(d) and agos_parts(d)]


def also_has_agos(other):
    what = "agOS too" if other["agos"] else "a part of an agOS install that was cut off"
    return f"{other['model']}, {other['size']}, has {what}, and this computer could start from the wrong disk. Take that disk out, or install on it"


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
    if size < GB:
        return f"{round(size / 1000**2)} MB"
    return f"{size / 1000 / GB:.1f} TB" if size >= 1000 * GB else f"{round(size / GB)} GB"


def mark(disk):
    """Changes with everything that a person would want to be asked about again: another disk, another
    partition, another file system."""
    fields = ("name", "type", "size", "model", "serial", "wwn", "fstype", "label", "partlabel", "pttype", "ptuuid", "partuuid", "uuid")
    all_of_it = [disk.get("seq"), disk.get("written"), *([d.get(f) for f in fields] for d in family(disk))]
    return hashlib.sha256(json.dumps(all_of_it).encode()).hexdigest()


def in_use(disk):
    """What holds this disk, or None: a RAID, LVM or an encrypted disk that is open can also have other
    disks in it."""
    for d in family(disk):
        if any(d.get("mountpoints") or []):
            return f"{d['path']} is in use at {next(m for m in d['mountpoints'] if m)}"
        for child in d.get("children") or []:
            if child["type"] != "part" or d is not disk:
                return f"{child['path']} uses {d['path']}"
    return None


def changed(before, now, ours=None):
    """Whether these are not the disks that somebody has seen. `ours` is the path of the one that an install
    has already changed: that one must only be the same disk."""

    def what(disk):
        return [disk["identity"], None if disk["path"] == ours else disk["mark"]]

    return sorted(map(what, before)) != sorted(map(what, now))


def name(disk):
    parts = ((disk.get("vendor") or "").strip(), (disk.get("model") or "").strip())
    return re.sub(r"[\s_]+", " ", " ".join(p for p in parts if p and p != "ATA")) or "Disk without a name"


def kind(disk):
    """Only when the kernel is sure. It also says "turns" for disks that it does not know."""
    if disk.get("tran") == "nvme":
        return "NVMe"
    if disk.get("card") == "MMC":
        return "eMMC"
    if disk.get("rota") is False:
        return "SSD"
    return "Hard disk" if disk.get("rota") and disk.get("tran") in ("sata", "ata", "sas") else ""


def partitions(disk):
    """So that a person recognises the disk. A disk can also be one file system without partitions."""
    parts = disk.get("children") or ([disk] if disk.get("fstype") else [])
    return [
        {
            "name": p["name"],
            "size": size_name(p["size"]),
            "holds": FILE_SYSTEMS.get(p.get("fstype"), p.get("fstype")) or p.get("parttypename") or "unknown",
            "label": p.get("label") or "",
        }
        for p in parts
    ]


def refusal(disk, disks):
    """Why this disk cannot be chosen, or None. install.py looks at all of this again before it erases."""
    if disk["size"] < SMALLEST:
        return "Too small, agOS needs 20 GB"
    if holder := in_use(disk):
        return f"In use: {holder}"
    if others := same_labels(disk["path"], disks):
        return f"{others[0]['model']} has agOS, and this computer could start from the wrong disk"
    return None


def describe(disk):
    return {
        "path": disk.get("id") or disk["path"],
        "device": disk["path"],
        "model": name(disk),
        "serial": (disk.get("serial") or "").strip(),
        "size": size_name(disk["size"]),
        "kind": kind(disk),
        "partitions": partitions(disk),
        "content": content(disk),
        "agos": has_agos(disk),
        "labels": bool(agos_parts(disk)),
        "too_small": disk["size"] < SMALLEST,
        "identity": json.dumps([disk["path"], *(disk.get(k) for k in ("id", "seq", "model", "serial", "wwn", "size"))]),
        "mark": mark(disk),
        # The start entries of the firmware name these.
        "partuuids": [p["partuuid"] for p in disk.get("children") or [] if p.get("partuuid")],
    }


def internal(disks):
    return [describe(d) | {"refused": refusal(d, disks)} for d in disks if is_internal(d) and not is_stick(d)]


def no_choice(disks):
    """What a person could look for in the list: disks that nobody can write on, and whether there are USB
    disks other than the stick."""
    others = [d for d in disks if is_disk(d) and not is_stick(d) and not is_internal(d)]
    return {
        "disks": [describe(d) | {"refused": "Read-only"} for d in others if not is_removable(d)],
        "removable": any(is_removable(d) for d in others),
    }


def sticks(disks):
    """The disks that can be the stick of this installer."""
    return [d["name"] for d in disks if d["type"] in ("disk", "rom") and any(p.get("label") == "AGOS-INSTALL" for p in family(d))]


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


def is_written(path, size, table=None, ends=256 * MIB, places=2000, length=64 << 10):
    """Whether there is anything but zeros at the start, at the end, and at many places between. `table` is
    the kind of a list of partitions that has none in it: that list itself does not count. In doubt, there
    is something, so that a person gets a question."""
    skip_first, skip_last = {"gpt": (24 << 10, 24 << 10), "dos": (512, 0)}.get(table, (0, 0))
    first, last = min(ends, size), max(size - ends, 0)
    chunks = [(at, MIB) for at in [*range(0, first, MIB), *range(last - last % MIB, size, MIB)]]
    if last - first > length:
        chunks += [((first + (last - first - length) * i // (places - 1)) // 4096 * 4096, length) for i in range(places)]
    zeros = bytes(MIB)

    def written(chunk):
        at, count = chunk
        count = min(count, size - at)
        data = os.pread(fd, count, at)
        if len(data) != count:
            raise OSError(f"{path} ends too early")
        start = min(max(skip_first - at, 0), count)
        end = max(min(size - skip_last - at, count), start)
        return data[start:end] != zeros[: end - start]

    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return True
    try:
        # Many at once: a disk with a motor then finds the shortest way through them.
        with concurrent.futures.ThreadPoolExecutor(16) as pool:
            jobs = [pool.submit(written, chunk) for chunk in sorted(set(chunks))]
            try:
                return any(job.result() for job in jobs)
            finally:
                pool.shutdown(cancel_futures=True)
    except OSError:
        return True
    finally:
        os.close(fd)


looked_at = {}


def is_written_now(disk):
    """is_written(), but not twice for a disk that is still the same one and got no write since then."""
    counter = read(f"/sys/block/{disk['name']}/stat").split()[6:7]
    now = (disk["seq"], disk["size"], disk.get("pttype"), counter)
    old = looked_at.get(disk["path"])
    if not (disk["seq"] and counter and old and old[0] == now):
        old = looked_at[disk["path"]] = (now, is_written(disk["path"], disk["size"], disk.get("pttype")))
    return old[1]


def stable_names():
    """The names that stay the same after a restart, by device. The most readable one."""
    names = {}
    folder = "/dev/disk/by-id"
    for name in sorted(os.listdir(folder), reverse=True) if os.path.isdir(folder) else []:
        device = os.path.realpath(f"{folder}/{name}")
        if device not in names or names[device].split("/")[-1].startswith(("wwn-", "nvme-eui.", "nvme-nvme.")):
            names[device] = f"{folder}/{name}"
    return names


def scan(say=lambda text: None):
    out = subprocess.run(["lsblk", "--json", "--bytes", "--output", COLUMNS], capture_output=True, text=True, check=True)
    disks = json.loads(out.stdout)["blockdevices"]
    names = stable_names()
    for disk in disks:
        disk["id"] = names.get(disk["path"])
        # The kernel counts every disk that comes, so another one at the same place has another number.
        disk["seq"] = read(f"/sys/block/{disk['name']}/diskseq")
        disk["card"] = read(f"/sys/block/{disk['name']}/device/type")
        if is_internal(disk) and not disk.get("children") and not disk.get("fstype"):
            say(f"Reading {name(disk)}, {size_name(disk['size'])}, to see if it is empty. A slow disk can take a minute")
            disk["written"] = is_written_now(disk)
    return disks
