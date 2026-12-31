"""Pure decisions. Nothing here connects to a machine or writes its disk."""

import re

MIB = 1024**2
# MemTotal excludes what the firmware and kernel reserve on a machine sold with 8 GB.
MIN_MEMORY = 7000
RESERVE = 1536 * MIB
USER = r"[a-z_][a-z0-9_-]{0,31}"


def target(value):
    if not re.fullmatch(USER + r"@[A-Za-z0-9][A-Za-z0-9._:-]*", value):
        raise ValueError("use USER@HOST, with an SSH host alias for special connection settings")
    return tuple(value.split("@"))


def reasons(f, serial=None, boot_bytes=128 * MIB, store_bytes=3 * 1024**3):
    problems = f["problems"].copy()
    checks = [
        (f["arch"] == "x86_64", "agOS needs a 64-bit Intel or AMD processor"),
        (f["root_disks"] == 1, "the root file system must be on one disk"),
        (f["safe_disk"], "the disk must be an internal, writable disk"),
        (re.fullmatch(r"/dev/disk/by-id/[a-zA-Z0-9._:+-]+", f["disk"]), "no stable name in /dev/disk/by-id"),
        (f["size"] >= 20 * 10**9, "the disk needs at least 20 GB"),
        (f["sector"] == 512, "the disk needs 512-byte logical sectors"),
        (f["unique"] and re.fullmatch(r"[A-Za-z0-9._:+-]+", f["serial"]), "no unique disk serial number"),
        (serial is None or serial == f["serial"], "the disk serial does not match --erase"),
        (not f["encrypted"], "the installer cannot open an encrypted disk"),
        (f["root_fs"] in ("ext4", "xfs") and f["root_uuid"], "the root must be ext4 or XFS with a UUID"),
        (f["root_free"] >= store_bytes + 256 * MIB, "too little space for the installer on the old root"),
        (f["boot_free"] >= boot_bytes + 32 * MIB, "too little space for the kernel and initrd on /boot"),
        (f["boot_type"] == "part" and f["boot_fs"] in ("ext2", "ext3", "ext4"),
         "GRUB needs /boot on a plain ext partition to reset a one-shot entry"),
        (f["grub"], "no GRUB with grub-reboot and a free custom.cfg"),
        (f["resets"], "GRUB does not clear a one-shot entry"),
        (not f["secure_boot"], "turn Secure Boot off first"),
        (f["mem"] >= MIN_MEMORY, "less than 8 GB of memory"),
        (f["nic"] and not f["wifi"], "the installer needs wired Ethernet"),
        (f["dhcp"], "the old address does not use DHCP"),
        (f["host_key"], "the old SSH server needs an Ed25519 host key"),
        (f["keys"], "no SSH public key for this user"),
        (f["home"] == "/home/" + f["user"], "the account needs its own folder under /home"),
    ]
    return problems + [text for passed, text in checks if not passed]


def answers(f):
    from config import catalogue

    present = dict(f, tailscale=f["tailnet"] or f.get("tailscale"))
    selected = [item["id"] for group in catalogue() for item in group["items"]
                if item["default"] and (not item["service"] or present.get(item["id"]))]
    return dict(version=1, name=f["name"], disk=f["disk"], timezone=f["timezone"],
                ssh_keys=f["keys"], bundle=selected, old_user=f["user"])


def verify_config(f, fleet):
    if len(fleet) != 1:
        raise ValueError("the config must have exactly one machine")
    machine = fleet[0]
    boot = "Uefi" if f["firmware"] == "uefi" else {"Bios": {"disk": f["disk"]}}
    if machine["name"] != f["name"] or machine["boot"] != boot:
        raise ValueError("the name or boot disk of this config differs from the plan")
    keys = {tuple(k.split()[:2]) for k in machine["ssh_keys"]}
    if not machine["ssh"] or any(tuple(k.split()[:2]) not in keys for k in f["keys"]):
        raise ValueError("keep SSH on and include the old SSH public keys")
    services = {s["name"] for s in machine["services"]}
    if (f["goat2"] and "goat2" not in services) or (f["tailnet"] and "tailscale" not in services):
        raise ValueError("keep GOAT and Tailscale enabled when moving their identity")
    old = f["user"]
    alias = {"path": "/etc/tmpfiles.d/agos-old-home.conf", "text": f"L /home/{old} - - - - /home/agent\n"}
    if old != "agent" and alias not in machine["files"]:
        raise ValueError(f"the config needs the tmpfiles rule for /home/{old} from the generated config")


def verify_space(available, needed=0):
    if available < RESERVE + needed:
        raise ValueError(f"too little free memory to install offline ({available // MIB} MiB available, "
                         f"{(needed + RESERVE) // MIB} MiB needed)")
