"""Looks at the old Linux and changes nothing. installer/remote sends this and files.py to its Python."""

import ipaddress
import json
import os
import pwd
import re
import shutil
import subprocess

ESP = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
GRUB_ONLY = "21686148-6449-6e6f-744e-656564454649"
# These have no file system, and nothing of a person: a part of GRUB, and the frame around other partitions.
EMPTY = (GRUB_ONLY, "0x5", "0xf", "0x85")


def output(*command, seconds=60):
    environment = dict(os.environ, LC_ALL="C")
    return subprocess.run(command, check=True, capture_output=True, text=True, timeout=seconds, env=environment).stdout.strip()


def read(path):
    try:
        with open(path, errors="replace") as file:
            return file.read().strip()
    except OSError:
        return ""


def reset_once(cfg, settings=""):
    """GRUB must forget the one-shot entry before it starts it, or the machine never comes back from it. Since 2.14, it
    can keep its settings in another place, outside of the file that we write."""
    return not re.search("^env_block=.", settings, re.M) and bool(re.search(r'if \[ "\$\{next_entry\}" \]\s*;\s*then\s+set default="\$\{next_entry\}"\s+'
                          r'set next_entry=\s+(if \[ "\$\{env_block\}" \]\s*;\s*then\s+save_env -f "\$\{env_block\}" next_entry\s+else\s+)?save_env next_entry\s', cfg))


def mounts():
    """{major:minor: [(folder, type)]}. The whole file system, and not a part of it that is shown twice."""
    found = {}
    for line in read("/proc/self/mountinfo").splitlines():
        left, _, right = line.partition(" - ")
        fields = left.split()
        if fields[3] == "/":
            folder = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), fields[4])
            found.setdefault(fields[2], []).append((folder, right.split()[0]))
    return found


def family(disk):
    yield disk
    for child in disk.get("children") or []:
        yield from family(child)


def look_at_volumes(parts, problems):
    """lsblk shows no volume that is not active, and an erase takes them all."""
    members = {os.path.realpath(p["name"]): p["name"] for p in parts if p.get("fstype") == "LVM2_member"}
    if not members:
        return
    try:
        groups = {os.path.realpath(p["pv_name"]): p for p in json.loads(output("pvs", "--reportformat", "json", "-o", "pv_name,vg_name"))["report"][0]["pv"]}
        volumes = json.loads(output("lvs", "-a", "--reportformat", "json", "-o", "vg_name,lv_name,lv_active"))["report"][0]["lv"]
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, IndexError):
        problems.append("LVM does not list its volumes, so this cannot show what would be lost. Look at: lvs -a")
        return
    for path, name in members.items():
        if path not in groups:
            problems.append(f"{name} has volumes that this Linux does not open, such as those of a virtual machine, and this cannot show what would be lost")
    ours = {groups[path]["vg_name"] for path in members if path in groups} - {""}
    for path, group in groups.items():
        if group["vg_name"] in ours and path not in members:
            problems.append(f"the volumes of {group['vg_name']} are also on {group['pv_name']}, which is on another disk")
    for one in volumes:
        if one["vg_name"] in ours and one["lv_active"] != "active":
            problems.append(f"the volume {one['vg_name']}/{one['lv_name']} is not active, so this cannot show what would be lost. Activate and mount it, or delete it")


def look_at_disks(problems):
    """The disk of the root file system, and what else is on it."""
    columns = "NAME,MAJ:MIN,TYPE,SIZE,RM,RO,TRAN,FSTYPE,UUID,PARTTYPE,SERIAL,MODEL,LOG-SEC,LABEL"
    disks = json.loads(output("lsblk", "-Jbp", "-o", columns))["blockdevices"]
    mounted = mounts()
    at = {p["name"]: sorted((f for f, _ in mounted.get(p["maj:min"], [])), key=len) for d in disks for p in family(d)}
    roots = [d for d in disks if any("/" in at[p["name"]] for p in family(d))]
    if not roots:
        return dict(root_disks=0, others=[], also_agos=[])
    disk = roots[0]
    parts = {p["name"]: p for p in family(disk)}.values()
    root = next(p for p in parts if "/" in at[p["name"]])
    boot = next((p for p in parts if "/boot" in at[p["name"]]), root)
    others = []
    also_agos = []
    filesystems = []
    look_at_volumes(parts, problems)
    for part in parts:
        kind = part.get("fstype")
        twin = next((p["name"] for d in disks for p in family(d) if part.get("uuid") and p.get("uuid") == part["uuid"] and p["name"] != part["name"]), None)
        if twin:
            problems.append(f"{part['name']} and {twin} have the same UUID, as after a copy of a disk, so the installer could read the wrong one. Take the other disk out")
        if not kind and part is not disk and (part.get("parttype") or "").lower() not in EMPTY:
            problems.append(f"{part['name']} ({part['size'] // 10**6} MB) has no file system that this knows, such as the disk of a virtual machine, so it "
                            "would be lost without a copy. Move what is in it, and delete it")
        if part is disk or part is root or not kind or kind in ("LVM2_member", "swap"):
            continue
        if (part.get("parttype") or "").lower() in (ESP, GRUB_ONLY) and not at[part["name"]]:
            continue
        if not at[part["name"]]:
            problems.append(f"{part['name']} has a file system ({kind}) that is not mounted, so this cannot show what "
                            "would be lost. Mount it, or delete it")
        elif kind not in ("ext2", "ext3", "ext4", "xfs", "vfat"):
            problems.append(f"{part['name']} at {at[part['name']][0]} has {kind}, and the installer reads only ext4, XFS and FAT")
        else:
            filesystems.append(dict(uuid=part["uuid"], fs=kind, at=at[part["name"]][0]))
    for other in disks:
        if other is disk or other["type"] != "disk":
            continue
        for part in family(other):
            # As in installer/stick/disks.py: a machine finds its own partitions by these.
            if part.get("label") in ("agos-root", "agos-boot", "AGOS-BOOT"):
                also_agos.append(part["name"])
            for folder in at[part["name"]]:
                if re.match(r"/(boot|home|var|usr|opt|srv|root|etc)(/|$)", folder):
                    problems.append(f"{folder} is on another disk ({part['name']}), and agOS would not find it")
        if other["size"] > 10**8 and not other["name"].startswith("/dev/zram"):
            others.append(f"{other['name']} ({(other.get('model') or 'no name').strip()}, {other['size'] // 10**9} GB)")
    names = sorted("/dev/disk/by-id/" + n for n in (os.listdir("/dev/disk/by-id") if os.path.isdir("/dev/disk/by-id") else [])
                   if os.path.realpath("/dev/disk/by-id/" + n) == disk["name"])
    names.sort(key=lambda n: n.split("/")[-1].startswith(("wwn-", "nvme-eui.", "nvme-nvme.")))
    serial = (disk.get("serial") or "").strip()
    return dict(
        disk=names[0] if names else "", model=(disk.get("model") or "").strip(), serial=serial, size=disk["size"],
        unique=sum((d.get("serial") or "").strip() == serial for d in disks) == 1,
        sector=disk.get("log-sec"), root_disks=len(roots), others=others, also_agos=also_agos,
        internal=disk["type"] == "disk" and not disk["rm"] and not disk["ro"] and disk.get("tran") != "usb",
        arrays=sorted({p["type"] for p in parts} - {"disk", "part", "lvm"}),
        encrypted=any(p["type"] == "crypt" or p.get("fstype") in ("crypto_LUKS", "BitLocker") for p in parts),
        root_fs=root.get("fstype"), root_uuid=root.get("uuid"),
        boot_fs=boot.get("fstype"), boot_uuid=boot.get("uuid"), boot_type=boot["type"], filesystems=filesystems,
    )  # fmt: skip


def look_at_keys(home):
    """Keys with a restriction, such as from= or command=, work only in the file that they are in."""
    keys, restricted = [], 0
    for line in read(home + "/.ssh/authorized_keys").splitlines():
        fields = line.split()
        if not fields or line.lstrip().startswith("#"):
            continue
        if len(fields) > 1 and re.fullmatch(r"(ssh|ecdsa|sk)-[a-z0-9@.-]+", fields[0]):
            key = " ".join(fields[:2])
            # A key that is cut off lets nobody in, here and in agOS.
            if subprocess.run(["ssh-keygen", "-lf", "-"], input=key + "\n", capture_output=True, text=True).returncode == 0:
                keys.append(key)
        else:
            restricted += 1
    return dict(keys=list(dict.fromkeys(keys)), restricted_keys=restricted)


def look_at_network():
    routes = json.loads(output("ip", "-j", "-4", "route", "show", "default") or "[]")
    nic = routes[0].get("dev", "") if routes else ""
    if not nic:
        return dict(nic="", wifi=False, dhcp=False, address="", client_id="")
    info = json.loads(output("ip", "-j", "-4", "addr", "show", "dev", nic))
    addresses = [a for n in info for a in n.get("addr_info", []) if a.get("scope") == "global"]
    index = read(f"/sys/class/net/{nic}/ifindex")
    # How it presents itself to the DHCP server. The installer does the same, so it gets the same address.
    lease = re.search(r"^CLIENTID=([0-9a-f]+)$", read(f"/run/systemd/netif/leases/{index}"), re.M)
    return dict(
        nic=nic, wifi=os.path.isdir(f"/sys/class/net/{nic}/wireless"), address=addresses[0]["local"] if addresses else "",
        virtual=not os.path.exists(f"/sys/class/net/{nic}/device"),
        dhcp=any(a.get("dynamic") for a in addresses) or routes[0].get("protocol") == "dhcp",
        client_id=lease[1] if lease else "",
    )  # fmt: skip


def look_at_grub(problems):
    cfg = read("/boot/grub/grub.cfg")
    needed = ("grub-reboot", "grub-editenv", "grub-script-check", "grub-mkrelpath", "systemd-run")
    custom = read("/boot/grub/custom.cfg")
    usable = all(map(shutil.which, needed)) and "custom.cfg" in cfg and (not custom or custom.startswith("# agOS\n"))
    settings = output("grub-editenv", "/boot/grub/grubenv", "list") if usable else ""
    if usable:
        waiting = re.search(r"^next_entry=(.+)$", settings, re.M)
        if waiting and waiting[1] != "agos-remote":
            problems.append(f"GRUB has another one-shot entry already: {waiting[1]}")
    return dict(grub=usable, resets=reset_once(cfg, settings))


def look_at_tailscale(problems):
    path = "/var/lib/tailscale/tailscaled.state"
    if not os.path.exists(path):
        return dict(tailscale=False, tailnet=False, tailnet_address="")
    tailnet, address = False, ""
    if shutil.which("tailscale"):
        try:
            status = json.loads(output("tailscale", "status", "--json", "--peers=false"))
            tailnet = status["BackendState"] == "Running"
            address = next((a for a in (status.get("Self") or {}).get("TailscaleIPs") or [] if "." in a), "")
        except (subprocess.SubprocessError, ValueError, KeyError):
            problems.append("Tailscale does not say whether it is signed in. Look at: tailscale status")
    if tailnet:
        try:
            with open(path) as file:
                plain = "_machinekey" in json.load(file)
        except ValueError:
            plain = False
        if not plain:
            problems.append("the sign-in of Tailscale is locked to this Linux, so it cannot move")
    return dict(tailscale=True, tailnet=tailnet, tailnet_address=address)


def look_at_containers(root=""):
    """The names of all containers, also of those that do not run. What they wrote outside of a volume is in no copy."""
    found = set()
    folder = f"{root}/var/lib/docker/containers"
    for one in listed(folder):
        try:
            found.add(json.loads(read(f"{folder}/{one}/config.v2.json"))["Name"].lstrip("/"))
        except (ValueError, KeyError):
            if os.path.isdir(f"{folder}/{one}"):
                found.add(one[:12])
    for store in listed(f"{root}/var/lib/containers/storage"):
        if store.endswith("-containers"):
            try:
                found |= {(one.get("names") or [one["id"][:12]])[0] for one in json.loads(read(f"{root}/var/lib/containers/storage/{store}/containers.json") or "[]")}
            except (ValueError, KeyError):
                found.add("some of Podman")
    # Containers of containerd without Docker, such as those of Kubernetes. It knows only the running ones.
    tasks = f"{root}/run/containerd/io.containerd.runtime.v2.task"
    found |= {f"{space}/{one[:12]}" for space in listed(tasks) if space != "moby" for one in listed(f"{tasks}/{space}")}
    return sorted(found)


def look_at_ports(home, root=""):
    """ports: [container, first port, last port, protocol] of what Docker opens to other machines, also for containers that
    do not run. The plan must say what it cannot list: a container in the network of the machine has no list of ports, and
    Podman has its own in a database."""
    found, host_network = set(), set()
    folder = f"{root}/var/lib/docker/containers"
    broken = (ValueError, KeyError, TypeError, AttributeError)
    for one in listed(folder):
        try:
            name = json.loads(read(f"{folder}/{one}/config.v2.json"))["Name"].lstrip("/")
        except broken:
            name = one[:12]
        try:
            settings = json.loads(read(f"{folder}/{one}/hostconfig.json"))
            if settings.get("NetworkMode") == "host":
                host_network.add(name)
                continue
            ports = [(inside, place) for inside, places in settings["PortBindings"].items() for place in places or []]
        except broken:
            continue
        for inside, place in ports:
            try:
                protocol = inside.split("/")[1]
                # Without a number, each start takes another one.
                first, _, last = place["HostPort"].partition("-")
                first, last = int(first), int(last or first)
                # No address means all of them.
                local = ipaddress.ip_address(place.get("HostIp") or "0.0.0.0").is_loopback
            except (*broken, IndexError):
                continue
            # SSH is open already, and the config refuses its number.
            if protocol in ("tcp", "udp") and not local and 0 < first <= last < 65536 and (first, last, protocol) != (22, 22, "tcp"):
                found.add((name, first, last, protocol))
    stores = [f"{root}{top}/containers/storage" for top in ("/var/lib", home + "/.local/share")]
    podman = any(read(f"{store}/{one}/containers.json") not in ("", "[]", "null") for store in stores for one in listed(store) if one.endswith("-containers"))
    return dict(ports=[list(port) for port in sorted(found)], host_network=sorted(host_network), podman=podman)


def look_at_home(home, devices, problems):
    """The home folder is what matters most, so it must be on what is copied. Names what is mounted below it."""
    elsewhere = []
    for line in read("/proc/self/mountinfo").splitlines():
        left, _, right = line.partition(" - ")
        folder, number = left.split()[4], left.split()[2].split(":")
        if folder.startswith(home + "/") and os.makedev(int(number[0]), int(number[1])) not in devices:
            elsewhere.append((folder, right.split()[0]))
    if os.lstat(home).st_dev not in devices:
        problems.append(f"{home} is on a file system that the installer cannot copy, such as NFS or an encrypted home folder")
    return elsewhere


def facts(user, rules):
    problems = []
    home = pwd.getpwnam(user)
    disks = look_at_disks(problems)
    secure = [read_bytes(f"/sys/firmware/efi/efivars/{n}") for n in listed("/sys/firmware/efi/efivars") if n.startswith("SecureBoot-")]
    place = Rules(rules, home.pw_dir)
    devices = {os.lstat(at).st_dev for at in ["/"] + [f["at"] for f in disks.get("filesystems", [])]}
    found = summarize("", place, devices)
    # A restart ends what is only in memory. That includes work that is in no commit.
    for line in read("/proc/self/mountinfo").splitlines():
        folder, kind = line.split()[4], line.partition(" - ")[2].split()[0]
        if kind == "tmpfs" and folder in ("/tmp", "/var/tmp", "/dev/shm"):
            for work in checkouts(folder, {os.lstat(folder).st_dev}):
                problems.append(f"{work} is a Git checkout that is only in memory. Move it below {home.pw_dir}")
    zone = os.path.realpath("/etc/localtime").partition("/zoneinfo/")[2] or read("/etc/timezone")
    return dict(
        disks, **look_at_keys(home.pw_dir), **look_at_network(), **look_at_grub(problems), **look_at_tailscale(problems), **look_at_ports(home.pw_dir),
        version=1, elsewhere=look_at_home(home.pw_dir, devices, problems), containers=look_at_containers(), user=user, uid=home.pw_uid, gid=home.pw_gid, home=home.pw_dir, home_is_folder=os.path.isdir(home.pw_dir) and not os.path.islink(home.pw_dir),
        name=os.uname().nodename.split(".")[0], arch=os.uname().machine,
        system=re.sub(r'.*^PRETTY_NAME="?([^"\n]*).*', r"\1", read("/etc/os-release"), flags=re.S | re.M),
        firmware="uefi" if os.path.isdir("/sys/firmware/efi") else "bios",
        secure_boot=any(value[4:5] == b"\1" for value in secure),
        mem=int(read("/proc/meminfo").split()[1]) // 1024,
        timezone={"Etc/UTC": "UTC", "": "UTC"}.get(zone, zone),
        boot_free=shutil.disk_usage("/boot").free, root_free=shutil.disk_usage("/").free,
        host_key=" ".join(read("/etc/ssh/ssh_host_ed25519_key.pub").split()[:2]),
        goat2=os.path.isdir(home.pw_dir + "/.goat2"), t3code=os.path.isdir(home.pw_dir + "/.t3"),
        orca=os.path.isdir(home.pw_dir + "/.config/orca"),
        files={action: sorted(((k, *v) for k, v in groups.items()), key=lambda g: -g[1]) for action, groups in found.items()},
        problems=problems,
    )  # fmt: skip


def listed(folder):
    return os.listdir(folder) if os.path.isdir(folder) else []


def read_bytes(path):
    with open(path, "rb") as file:
        return file.read()
