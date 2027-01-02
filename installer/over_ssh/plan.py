"""What the plan decides, from what the probe found. Nothing here connects to a machine or writes on one."""

import ipaddress
import re

MIB = 1024**2
GB = 1000**3
# What Linux shows of the memory of a PC that was sold with 8 GB. The rest belongs to the firmware.
MIN_MEMORY = 7000 * MIB
# What one install needs in memory, beside the image, the downloads and the files. Seen: less than 0.5 GB.
RESERVE = 1536 * MIB
# The running installer and the programs of a config with GOAT, in memory.
RUNNING = 2300 * MIB
# The image, before anybody has made it.
IMAGE = 2000 * MIB
KERNEL = 100 * MIB
# What a config needs on the old disk beside the image, twice: as it comes, and as it travels. Seen: 2.7 GB without GOAT.
DOWNLOADS = 4096 * MIB
SMALLEST_DISK = 20 * GB


def target(value):
    """The value goes to ssh, so it must not look like an option."""
    if not re.fullmatch(r"[a-z_][a-z0-9_.-]{0,31}@[A-Za-z0-9][A-Za-z0-9._:-]*", value):
        raise ValueError("use USER@HOST. HOST is an address, or a name of your ~/.ssh/config")
    return tuple(value.split("@"))


def address(value):
    """An IPv4 address, or nothing."""
    try:
        return str(ipaddress.IPv4Address(value))
    except ValueError:
        return ""


def name_of(size):
    for unit, amount in (("GB", GB), ("MB", 1000**2)):
        if size >= amount:
            return f"{size / amount:.1f} {unit}" if size < 10 * amount else f"{size / amount:.0f} {unit}"
    return f"{-(-size // 1000)} KB"


def total(facts, *actions):
    return sum(group[1] for action in actions for group in facts["files"][action])


def reasons(facts, image=IMAGE, kernel=KERNEL, room=None):
    """Every reason why this machine cannot be installed this way. `room` is the free space for its files here."""
    if not facts["root_disks"]:
        return [*facts["problems"], "no disk holds the root file system"]
    free = facts["mem"] * MIB - image - RUNNING - RESERVE
    # Settings and sessions are text: they take less than half of their size, compressed.
    moving = total(facts, "first") * 2 // 5
    copy = total(facts, "first", "home", "again", "kept")
    checks = [
        (facts["arch"] == "x86_64", "agOS needs a 64-bit Intel or AMD processor"),
        (facts["mem"] * MIB >= MIN_MEMORY, f"it has {name_of(facts['mem'] * MIB)} of memory, and the installer needs a machine with 8 GB"),
        (moving <= max(free, 0), f"about {name_of(moving)} of files must travel in memory, and {name_of(max(free, 0))} is free for them. "
                                 f"The biggest: {biggest(facts['files']['first'])}"),
        (facts["root_disks"] == 1, "its system is on more than one disk"),
        (not facts["also_agos"], f"another disk has agOS already ({', '.join(facts['also_agos'])}), and it could start from the wrong one. Take that disk out"),
        (facts["internal"], "its system is on a disk that can be taken out, or that cannot be written"),
        (not facts["arrays"], f"the installer cannot read this disk: it is part of {', '.join(facts['arrays'])}"),
        (not facts["encrypted"], "the disk is encrypted, and the installer cannot open it"),
        (re.fullmatch(r"/dev/disk/by-id/[A-Za-z0-9._:+-]+", facts["disk"]), "the disk has no name in /dev/disk/by-id"),
        (facts["unique"] and re.fullmatch(r"[A-Za-z0-9._:+-]+", facts["serial"]), "the disk has no serial number of its own, so it cannot be confirmed"),
        (facts["size"] >= SMALLEST_DISK, f"the disk has {name_of(facts['size'])}, and agOS needs {name_of(SMALLEST_DISK)}"),
        (facts["sector"] == 512, f"the disk has sectors of {facts['sector']} bytes, and the installer knows only 512"),
        (facts["root_fs"] in ("ext4", "xfs") and facts["root_uuid"], f"the root file system is {facts['root_fs']}, and the installer reads only ext4 and XFS"),
        (facts["root_free"] >= image + DOWNLOADS, f"/ has {name_of(facts['root_free'])} free, and the installer needs {name_of(image + DOWNLOADS)}"),
        (facts["boot_free"] >= kernel + 32 * MIB, f"/boot has {name_of(facts['boot_free'])} free, and the installer needs {name_of(kernel + 32 * MIB)}"),
        (facts["grub"], "it does not start with GRUB, or GRUB has a custom.cfg that is not ours"),
        # GRUB cannot write on LVM. Then the one-shot entry would start again and again.
        (facts["boot_type"] == "part" and facts["boot_fs"] in ("ext2", "ext3", "ext4") and facts["resets"],
         "GRUB cannot forget a one-shot entry here, so the old Linux would not come back. It needs /boot on ext4 and not on LVM"),
        (not facts["secure_boot"], "Secure Boot is on. Turn it off in the firmware settings"),
        (facts["nic"] and not facts["wifi"], "it has no network, or only Wi-Fi. Connect a cable"),
        (not facts["nic"] or facts["wifi"] or not facts.get("virtual"), f"its network goes through {facts['nic']}, which is not a network card"),
        (not facts["nic"] or facts["dhcp"], "its address is fixed and not from DHCP, so agOS would get another one"),
        (facts["host_key"], "its SSH server has no Ed25519 key"),
        (facts["keys"], f"{facts['user']} has no public key in ~/.ssh/authorized_keys"),
        (re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?", facts["name"]) and facts["name"] != "vm", f"agOS cannot keep the name {facts['name']}: use lower-case letters, digits and hyphens"),
        (re.fullmatch(r"[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*", facts["timezone"]), f"it has no time zone that agOS knows: {facts['timezone']}"),
        (facts["home"] == "/home/" + facts["user"] and facts["home_is_folder"], f"{facts['user']} must have a folder of its own, /home/{facts['user']}"),
        (room is None or room >= copy, f"its files have up to {name_of(copy)}, and here only {name_of(room or 0)} is free. AGOS_REMOTE_STATE names another folder for them"),
    ]  # fmt: skip
    return facts["problems"] + [text for passed, text in checks if not passed]


def biggest(groups, count=3):
    return ", ".join(f"{name} ({name_of(size)})" for name, size, _ in groups[:count]) or "none"


def describe(facts):
    """The plan, line by line."""
    files = facts["files"]
    kept = [("home folder, first", "first", "in memory, so it is there at the first start"),
            ("home folder, rest", "home", "comes back after the first start, or before it when memory is enough"),
            ("home folder, made again", "again", "stays in the copy here: programs get it again"),
            ("outside the home folder", "kept", "stays in the copy here, and is not put back"),
            ("in no copy", "gone", "lost")]  # fmt: skip
    lines = [
        f"Machine    {facts['name']}: {facts['system']}, {facts['firmware'].upper()}, {name_of(facts['mem'] * MIB)} of memory, {facts['timezone']}",
        f"Erases     {facts['model'] or 'a disk without a name'}, {name_of(facts['size'])}, serial number {facts['serial']}",
        f"Stays      name, SSH host key{', sign-in of Tailscale' if facts['tailnet'] else ''}{', GOAT' if facts['goat2'] else ''}",
        f"Changes    the user {facts['user']} becomes agent. /home/{facts['user']} stays as a link" if facts["user"] != "agent" else "User       agent",
    ]
    for title, action, what in kept:
        if files[action]:
            lines.append(f"Files      {title}, {name_of(total(facts, action))}: {what}")
            lines += [f"             {name_of(size):>8}  {name}" for name, size, _ in files[action]]
    if facts["containers"]:
        names = facts["containers"]
        lines.append(f"LOST       what {len(names)} container{'s' * (len(names) > 1)} wrote outside of a volume: {', '.join(names[:8])}{', ...' * (len(names) > 8)}. "
                     "It is in no copy. To keep it, use 'docker cp' or 'podman cp' first")  # fmt: skip
    if facts["ports"]:
        lines += closed(facts["ports"])
    if facts["host_network"]:
        lines.append(f"Closed     every port of {', '.join(facts['host_network'])}: Docker runs this in the network of the machine, so nobody can list its ports here. "
                     "Each port that it listens on needs a line in the config")  # fmt: skip
    if facts["podman"]:
        lines.append("Closed     ports of Podman containers. They are not read: look with 'podman ps -a' and 'sudo podman ps -a' before the erase")
    for folder, kind in facts["elsewhere"]:
        lines.append(f"Not copied {folder}: it is another file system ({kind})")
    if facts["others"]:
        lines.append(f"Untouched  {', '.join(facts['others'])}. agOS does not mount them")
    if facts["restricted_keys"]:
        lines.append(f"Note       {facts['restricted_keys']} SSH keys with a restriction stay in ~/.ssh/authorized_keys, and do not open the installer")
    if facts["tailscale"] and not facts["tailnet"]:
        lines.append("Note       Tailscale is not signed in, and it will not be on agOS")
    return lines


def closed(ports):
    """The published ports of the old containers, and the lines that open them in a machine of the config."""
    names = [f"{name} {first}{f'-{last}' * (last > first)}{'/udp' * (protocol == 'udp')}" for name, first, last, protocol in ports]
    rules = sorted({tuple(port[1:]) for port in ports})
    # The short form knows only single ports of TCP.
    short = [str(first) for first, last, protocol in rules if protocol == "tcp" and first == last]
    long = [f"Port {{ number: {first}{f', to: {last}' * (last > first)}{', udp: true' * (protocol == 'udp')} }}"
            for first, last, protocol in rules if protocol == "udp" or last > first]  # fmt: skip
    lines = [f"Closed     ports of Docker containers that were open to other machines: {', '.join(names)}",
             "           agOS keeps them closed until its config opens them, also for a container that you start again:"]  # fmt: skip
    if short:
        lines.append(f"             open_ports: [{', '.join(short)}]")
    if long:
        lines.append(f"             parts: [Part {{ ports: [{', '.join(long)}] }}]")
    return lines


def answers(facts, catalogue):
    """The default bundle. A server that needs a sign-in comes only when the machine had it."""
    selected = [item["id"] for group in catalogue for item in group["items"]
                if item["default"] and (not item["service"] or item["id"] == "maker-agents" or facts.get(item["id"]))]  # fmt: skip
    return dict(version=1, name=facts["name"], disk=facts["disk"], timezone=facts["timezone"],
                ssh_keys=facts["keys"], bundle=selected, old_user=facts["user"])  # fmt: skip


def wrong_config(facts, fleet):
    """Why this config would lock everybody out, or lose what the machine is."""
    if len(fleet) != 1:
        return ["it must have exactly one machine"]
    machine = fleet[0]
    boot = "Uefi" if facts["firmware"] == "uefi" else {"Bios": {"disk": facts["disk"]}}
    keys = {tuple(k.split()[:2]) for k in machine["ssh_keys"]}
    services = {s["name"] for s in machine["services"]}
    user = facts["user"]
    link = f"L /home/{user} - - - - /home/agent"
    checks = [
        (machine["name"] == facts["name"], f'name must be "{facts["name"]}"'),
        (machine["boot"] == boot, f"boot must be {boot}"),
        (machine["ssh"], "ssh must be true"),
        (all(tuple(k.split()[:2]) in keys for k in facts["keys"]), "ssh_keys must have every key that opens the machine now"),
        (not facts["goat2"] or "goat2" in services, "services must have goat2(), because the machine runs GOAT"),
        (not facts["tailnet"] or "tailscale" in services, "services must have tailscale(), because the machine is in a tailnet"),
        (user == "agent" or any(f["path"].startswith("/etc/tmpfiles.d/") and link in f["text"].splitlines() for f in machine["files"]),
         f'files must have a file in /etc/tmpfiles.d with the line "{link}"'),
        (not machine.get("home", {}).get("folders"), "home.folders must be empty: an install over SSH does not bring those folders yet. Add them in agOS, with agos apply"),
    ]  # fmt: skip
    return [text for passed, text in checks if not passed]
