"""The installer, in the memory of the machine. installer/remote calls it over SSH, as root.

    early               on the old Linux: download what an install needs. See early.sh
    adopt               take the name, the SSH host keys and the tailnet login from the disk
    watch               says what happens, one JSON line for each change. While it runs, the old Linux waits
    get                 download and check all that an install needs
    pack NAME           one of the archives, to standard output: first, home or kept
    put NAME SHA256     an archive from standard input, for a machine whose disk is erased already
    accept SHA256...    the other side has the same archives
    install SERIAL      erase that disk and install. It goes on without any connection
    renew               take the program and the config in WORK/new, for the next try
    newer               what somebody has made in agOS since the install, when this installer is back
    start-agos          start that agOS again
"""

import collections
import concurrent.futures
import contextlib
import fcntl
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import traceback

import files
import plan

WORK = "/.agos-remote"
OLD = "/old"
ADOPTED = f"{WORK}/adopted"
TAILNET = "/run/agos-tailnet"
RECOVERY = "agos.recovery" in open("/proc/cmdline").read().split() if os.path.exists("/proc/cmdline") else False
SERVERS = ("goat2", "t3code", "orca")
# The system that this runs in. Only the tests have another one.
TOP = ""
AGENT = (1000, 100)
ARCHIVES = ("first", "home", "kept")
BLOCK = 1 << 20
KERNEL = "/proc/sys/kernel"
BOOTED = "/run/booted-system"


class Failed(Exception):
    pass


def run(*command, **options):
    """Its output, or its last lines as the reason of the failure."""
    done = subprocess.run(command, capture_output=True, text=True, errors="replace", **options)
    if done.returncode:
        lines = (done.stderr or done.stdout).strip().splitlines()
        raise Failed(f"{os.path.basename(command[0])}: " + (" / ".join(lines[-4:]) or f"ended with {done.returncode}"))
    return done.stdout


def facts():
    with open(f"{WORK}/facts.json") as file:
        return json.load(file)


def state(**changes):
    """What `watch` shows. One writer at a time."""
    with open(f"{WORK}/state.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            with open(f"{WORK}/state.json") as file:
                now = json.load(file)
        except FileNotFoundError:
            now = dict(phase="ready", step="", error="", archives={}, got=False, accepted=False, on_disk=False, used=False, cut_off=False)
        if changes:
            now.update(changes)
            with open(f"{WORK}/state.new", "w") as file:
                json.dump(now, file)
            os.replace(f"{WORK}/state.new", f"{WORK}/state.json")
    return now


def step(text):
    state(step=text)
    print(f"step {text}", file=sys.stderr, flush=True)


def claim(who):
    """"erase", or "return" for the way back to the old Linux. Never both: only the first one can make this link."""
    with contextlib.suppress(FileExistsError):
        os.symlink(who, f"{WORK}/decided")
    return decided() == who


def decided():
    with contextlib.suppress(FileNotFoundError):
        return os.readlink(f"{WORK}/decided")


def available():
    with open("/proc/meminfo") as file:
        return next(int(line.split()[1]) * 1024 for line in file if line.startswith("MemAvailable"))


def enough_memory(what):
    if available() < plan.RESERVE:
        raise Failed(f"too little memory is left after {what}: {plan.name_of(available())}, and the install needs {plan.name_of(plan.RESERVE)}")


# The old disk. Only to read, and also a journal is not written back.


def old_filesystems():
    """{where it is here: what the plan says about it}. A folder comes before what is mounted in it."""
    machine = facts()
    every = [dict(uuid=machine["root_uuid"], fs=machine["root_fs"], at="/"), *sorted(machine["filesystems"], key=lambda f: len(f["at"]))]
    return {OLD + one["at"].rstrip("/"): one for one in every}


def on_the_disk(device):
    """Two disks can have a file system with the same UUID, when one is a copy of the other. Only the disk that is erased counts."""
    found, left = set(), json.loads(run("lsblk", "--json", "--inverse", "--output", "PATH,TYPE,SERIAL", device))["blockdevices"]
    while left:
        one = left.pop()
        left += one.get("children") or []
        if one["type"] == "disk":
            found.add((one["serial"] or "").strip())
    if found != {facts()["serial"]}:
        raise Failed(f"{device} is not on the disk {facts()['serial']}, but on {', '.join(sorted(found)) or 'none'}")


def mount_old(clean=True):
    """All of it, or nothing. Without `clean`, also when the old Linux has not written all of its journal: then the
    last changes are missing, so that is good for the keys of the machine, and not for a copy."""
    places = old_filesystems()
    if all(os.path.ismount(place) for place in places):
        return
    leave_old()
    run("vgchange", "-ay")
    run("udevadm", "settle")
    os.makedirs(OLD, exist_ok=True)
    quiet = {} if clean or RECOVERY else {"xfs": "ro,norecovery", "ext3": "ro,noload", "ext4": "ro,noload"}
    try:
        for place, one in places.items():
            device = os.path.realpath(f"/dev/disk/by-uuid/{one['uuid']}")
            on_the_disk(device)
            # Then the kernel cannot write a journal back, and refuses when it has to. The disk of agOS is ours, and its
            # journal can have the mark that somebody has worked there.
            if not RECOVERY:
                run("blockdev", "--setro", device)
            try:
                run("mount", "-t", one["fs"], "-o", quiet.get(one["fs"], "ro"), device, place)
            except Failed as error:
                raise Failed(f"{one['at']} of the old Linux cannot be read, or it was not shut down cleanly. That Linux repairs it when it starts ({error})") from error
    except BaseException:
        leave_old()
        raise


def leave_old():
    if os.path.ismount(OLD):
        run("umount", "--recursive", OLD)
    for one in old_filesystems().values():
        if os.path.exists(f"/dev/disk/by-uuid/{one['uuid']}"):
            run("blockdev", "--setrw", f"/dev/disk/by-uuid/{one['uuid']}")
    # An active volume holds the disk.
    run("vgchange", "-an")
    run("udevadm", "settle")


def adopt():
    os.makedirs(ADOPTED, mode=0o700, exist_ok=True)
    machine = facts()
    if RECOVERY:
        # The disk is ours by now.
        machine.update(root_uuid=next(w[10:] for w in open("/proc/cmdline").read().split() if w.startswith("agos.root=")), root_fs="xfs", filesystems=[])
        with open(f"{WORK}/facts.json", "w") as file:
            json.dump(machine, file)
    # A disk that cannot be read can have work on it.
    more = dict(phase="recovery", used=True, cut_off=False, on_disk=True) if RECOVERY else {}
    try:
        mount_old(clean=False)
        if RECOVERY:
            more.update(used=os.path.exists(f"{OLD}/.agos-remote/reached"), cut_off=not os.path.exists(f"{OLD}/.agos-remote/installed"))
        # In recovery, load.sh has them already, also when agOS has lost them. But a login can be newer.
        names = [] if RECOVERY else [f"etc/ssh/{n}" for n in os.listdir(f"{OLD}/etc/ssh") if n.startswith("ssh_host_")]
        for name in [*names, "var/lib/tailscale/tailscaled.state"]:
            if os.path.exists(f"{OLD}/{name}"):
                shutil.copy2(f"{OLD}/{name}", f"{ADOPTED}/{os.path.basename(name)}")
        leave_old()
    except (Failed, OSError) as error:
        if not RECOVERY:
            raise
        # Somebody must be able to log in and look.
        print(f"The disk cannot be read: {error}", file=sys.stderr, flush=True)
    # From here on, the file is there for everybody who asks what this machine does.
    state(**more, step="")
    for name in ("ssh_host_ed25519_key", "ssh_host_ed25519_key.pub"):
        shutil.copy2(f"{ADOPTED}/{name}", f"/etc/ssh/{name}")
    # The installer works on a copy, so the new system gets it as it was.
    if machine["tailnet"] and os.path.exists(f"{ADOPTED}/tailscaled.state"):
        os.makedirs(TAILNET, mode=0o700, exist_ok=True)
        shutil.copyfile(f"{ADOPTED}/tailscaled.state", f"{TAILNET}/tailscaled.state")
    os.makedirs("/root/.ssh", mode=0o700, exist_ok=True)
    with open("/root/.ssh/authorized_keys", "w") as file:
        file.writelines(f"{key}\n" for key in machine["keys"])
    with open("/proc/sys/kernel/hostname", "w") as file:
        file.write(machine["name"])
    write_network(machine["client_id"])


def write_network(client_id):
    """Asks for an address with the same words as the old Linux, so the answer is the same address."""
    how = "ClientIdentifier=mac\n"
    if client_id.startswith("ff") and len(client_id) > 14:
        raw = ":".join(client_id[i:i + 2] for i in range(14, len(client_id), 2))
        how = f"ClientIdentifier=duid\nDUIDType={int(client_id[10:14], 16)}\nDUIDRawData={raw}\nIAID={int(client_id[2:10], 16)}\n"
    folder = "/run/systemd/network"
    os.makedirs(folder, exist_ok=True)
    with open(f"{folder}/10-agos.network", "w") as file:
        file.write(f"[Match]\nType=ether\nKind=!*\n\n[Network]\nDHCP=ipv4\nIPv6AcceptRA=yes\n\n[DHCPv4]\n{how}")
    # The service that reads it is not root.
    os.chmod(folder, 0o755)
    os.chmod(f"{folder}/10-agos.network", 0o644)


def next_address():
    """agOS asks for an address in the way of dhcpcd. This asks what it will get, and takes nothing."""
    routes = json.loads(run("ip", "-json", "-4", "route", "show", "default"))
    if not routes:
        return ""
    done = subprocess.run(["dhcpcd", "--test", "--ipv4only", "--noarp", "--timeout", "15", routes[0]["dev"]], capture_output=True, text=True)
    found = [line.partition("=")[2].strip("'\"") for line in done.stdout.splitlines() if line.startswith("new_ip_address=")]
    return found[0] if found else ""


# All that the install needs, while the old Linux can still come back.


def base():
    with open("/etc/agos-installer.json") as file:
        return json.load(file)[facts()["firmware"]]


def wait_for_network(correct=True, seconds=90):
    import net

    end = time.monotonic() + seconds
    while True:
        try:
            now = net.probe()
            if correct:
                # Its old Linux can keep its clock in local time, and must find it as it was.
                net.correct_clock(now, keep=False)
            return
        except net.NoNetwork as error:
            if time.monotonic() > end:
                raise Failed(str(error)) from error
            time.sleep(2)


def of_servers():
    """What nix/server.sh has made here: the programs, and the list that says that all of their files are there. Nothing
    without a server: a folder that we make ourselves would be of root in the new home folder too."""
    return [path for path in ("home/agent/.local", *(f"var/lib/{name}" for name in SERVERS)) if os.path.isdir(f"{TOP}/{path}")]


def put_servers(root):
    for path in of_servers():
        os.makedirs(os.path.dirname(f"{root}/{path}"), exist_ok=True)
        run("cp", "--archive", f"{TOP}/{path}", os.path.dirname(f"{root}/{path}"))


def early():
    """The same downloads, but on the old Linux, while the machine still does its work. See early.sh."""
    before = set(os.listdir("/nix/store"))
    wait_for_network(correct=False)
    download()
    new = [f"/nix/store/{n}" for n in set(os.listdir("/nix/store")) - before]
    valid = [p for p in new if subprocess.run(["nix-store", "--check-validity", p], capture_output=True).returncode == 0]
    with open(f"{WORK}/early.nar", "wb") as file:
        subprocess.run(["nix-store", "--export", *valid], check=True, stdout=file)
    run("tar", "--create", f"--file={WORK}/early.tar", "--numeric-owner", f"--directory={TOP}/", *(of_servers() or ["--files-from=/dev/null"]))


def use_early():
    if not os.path.exists(f"{WORK}/early.sha256"):
        step("No good download from the old Linux is here, so get it again")
        return
    with open(f"{WORK}/early.nar", "rb") as file:
        run("nix-store", "--import", stdin=file)
    run("tar", "--extract", f"--file={WORK}/early.tar", "--numeric-owner", "--same-owner", f"--directory={TOP}/")
    for name in ("sha256", "nar", "tar"):
        os.remove(f"{WORK}/early.{name}")


def get():
    machine, first = facts(), state()["phase"] == "ready"
    if first:
        # Before the downloads and the copy, which take minutes.
        step("Check the old disk")
        mount_old()
        leave_old()
    step("Check the network and the clock")
    wait_for_network()
    if machine["tailnet"]:
        step("Sign in to the tailnet as this machine")
        for _ in range(30):
            if tailnet_runs():
                break
            time.sleep(2)
        else:
            raise Failed("the tailnet does not take the login of this machine")
    if first:
        use_early()
    download()
    enough_memory("the downloads")
    state(got=True, next_address=next_address())
    step("All programs are in memory")


def download():
    """What a config needs beside the image. What is here already comes from no server."""
    machine = facts()
    step("Check the config")
    config = run("agos-evaluate", "--with-source", f"{WORK}/config/config")
    fleet = json.loads(config)["machines"]
    wrong = plan.wrong_config(machine, fleet)
    if wrong:
        raise Failed("this config does not fit the machine: " + "; ".join(wrong))
    servers = [n for n in SERVERS if any(s["name"] == n for s in fleet[0]["services"])]
    step(" and ".join(["Get the packages of the config", *servers]))
    system = base()
    paths = run(f"{system}/agos/compose", system, machine["name"], input=config).split()
    copies, recipes = [], []
    for path in paths:
        recipe = f"{system}/agos/downloads/{os.path.basename(path)}"
        if os.path.exists(recipe):
            recipes.append(os.path.realpath(recipe))
        else:
            copies.append(path)
    # All at once: the machine may be away while they come.
    with concurrent.futures.ThreadPoolExecutor() as pool:
        each = [pool.submit(get_server, system, name, server_folder(name)) for name in servers]
        each.append(pool.submit(get_packages, copies, recipes))
        said = time.monotonic()
        while concurrent.futures.wait(each, timeout=1).not_done:
            if time.monotonic() - said > 20:
                said = time.monotonic()
                for name in servers:
                    with contextlib.suppress(OSError), open(f"{TOP}/var/lib/{name}/agos-state") as file:
                        step(f"{name}: {file.read().strip()}")
        for one in each:
            one.result()


def get_packages(copies, recipes):
    """First what the cache has, and then the recipes, such as Claude Code, in a process of their own. Nix runs a recipe in
    a fork of itself. What another thread has locked at that moment, for example to copy from the cache, stays locked in
    the fork, and it can wait forever. nix/agos/apply.sh has the same rule."""
    for paths in (copies, recipes):
        if paths:
            again(lambda paths=paths: run("xargs", "nix-store", "--realise", input="\n".join(paths)))


def server_folder(name):
    """Where agOS has it too, because nix/server.sh takes what is there."""
    folder = f"{TOP}/var/lib/{name}"
    # On the old Linux nothing of this is there, and our umask would keep agent out.
    for parent in (f"{TOP}/var", f"{TOP}/var/lib"):
        if not os.path.isdir(parent):
            os.mkdir(parent)
            os.chmod(parent, 0o755)
    os.makedirs(folder, exist_ok=True)
    os.chown(folder, *AGENT)
    return folder


def get_server(system, name, folder):
    """nix/server.sh tries again by itself, and says how it is in this folder."""
    run("setpriv", "--reuid=1000", "--regid=100", "--clear-groups", "env", "HOME=/home/agent", f"STATE_DIRECTORY={folder}",
        "timeout", "3600", "bash", f"{system}/etc/agos/server", name, "--only-get")  # fmt: skip
    for left in os.listdir(folder):
        if not left.startswith("files-"):
            os.remove(f"{folder}/{left}")


def again(function, tries=3):
    """A download can break, and the server is back a moment later."""
    for left in reversed(range(tries)):
        try:
            return function()
        except Failed:
            if not left:
                raise
            time.sleep(5)


def tailnet_runs():
    done = subprocess.run(["tailscale", "status", "--json", "--peers=false"], capture_output=True, text=True)
    return done.returncode == 0 and json.loads(done.stdout)["BackendState"] == "Running"


# The files.


def lists():
    """{archive: [paths]}. Each has the folders above its files, so that they get their owner and mode back."""
    machine = facts()
    with open(f"{WORK}/program/files.tsv") as file:
        rules = files.Rules(files.parse(file.read()), machine["home"])
    devices = {os.lstat(OLD + at).st_dev for at in ["", *(f["at"] for f in machine["filesystems"])]}
    found = {name: collections.OrderedDict() for name in ARCHIVES}
    said = time.monotonic()
    for number, (action, path, _) in enumerate(files.walk(OLD, rules, devices)):
        # The other side stops waiting for a disk that gives no more answers.
        if time.monotonic() - said > 10:
            said = time.monotonic()
            state(looked_at=number)
        if action == "gone":
            continue
        top = machine["home"] if action in ("first", "home") else ""
        into = found["kept" if action == "again" else action]
        above = path[len(top) + 1:].split("/")[:-1]
        for i in range(1, len(above) + 1):
            into.setdefault("/".join(above[:i]))
        if path != top:
            into.setdefault(path[len(top) + 1:])
    return found


def pack(name):
    if name not in ARCHIVES:
        raise Failed(f"there is no archive {name}")
    machine = facts()
    mount_old()
    if not all(os.path.exists(f"{WORK}/{each}.list") for each in ARCHIVES):
        step("Look at all files")
        for each, paths in lists().items():
            with open(f"{WORK}/{each}.new", "wb") as file:
                file.write(b"".join(os.fsencode(p) + b"\0" for p in paths))
            # A list that is not complete would be a copy that is not complete, with the right checksums.
            os.replace(f"{WORK}/{each}.new", f"{WORK}/{each}.list")
    step(f"Copy the files: {name}")
    # The folder first: tar opens the names of the list in the folder that it knows by then.
    where = OLD if name == "kept" else OLD + machine["home"]
    command = ["tar", "--create", f"--directory={where}", "--null", "--no-recursion", "--verbatim-files-from", f"--files-from={WORK}/{name}.list",
               "--numeric-owner", "--acls", "--xattrs", "--xattrs-include=user.*", "--xattrs-include=security.capability", "--sparse"]  # fmt: skip
    if name != "kept":
        for kind, old, new in (("owner", machine["uid"], f"agent:{AGENT[0]}"), ("group", machine["gid"], f"users:{AGENT[1]}")):
            with open(f"{WORK}/{kind}.map", "w") as file:
                file.write(f"+{old} {new}\n")
            command.append(f"--{kind}-map={WORK}/{kind}.map")
    copy = f"{WORK}/{name}.tar.zst"
    inside = open(copy, "wb") if name != "kept" else None
    digest, size, checked = hashlib.sha256(), 0, 0
    with open(f"{WORK}/{name}.log", "w") as log:
        tar = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=log)
        zstd = subprocess.Popen(["zstd", "-3", "-T0", "-q", "-c"], stdin=tar.stdout, stdout=subprocess.PIPE, stderr=log)
        tar.stdout.close()
        while block := zstd.stdout.read(BLOCK):
            digest.update(block)
            sys.stdout.buffer.write(block)
            if inside:
                inside.write(block)
                if size >= checked:
                    checked = size + 32 * BLOCK
                    if available() < plan.RESERVE:
                        inside.close()
                        inside = None
                        os.remove(copy)
                        if name == "first":
                            raise Failed("the files that travel in memory do not fit. The biggest folders are in the plan: make them smaller, and run it again")
            size += len(block)
        sys.stdout.buffer.flush()
        bad = tar.wait() or zstd.wait()
    if inside:
        inside.close()
    if bad:
        with open(f"{WORK}/{name}.log") as log:
            raise Failed(f"a file of the old disk cannot be read: {' / '.join(log.read().strip().splitlines()[-3:])}")
    archives = state()["archives"]
    archives[name] = dict(sha256=digest.hexdigest(), size=size, in_memory=os.path.exists(copy))
    state(archives=archives)


def put(name, wanted):
    if name not in ("first", "home"):
        raise Failed(f"there is no archive {name}")
    step(f"Take the files: {name}")
    digest, size = hashlib.sha256(), 0
    with open(f"{WORK}/{name}.new", "wb") as file:
        while block := sys.stdin.buffer.read(BLOCK):
            if size % (32 * BLOCK) < BLOCK and available() < plan.RESERVE:
                os.remove(f"{WORK}/{name}.new")
                raise Failed(f"{name} does not fit in the memory")
            digest.update(block)
            file.write(block)
            size += len(block)
    if digest.hexdigest() != wanted:
        raise Failed(f"{name} came with other bytes")
    os.replace(f"{WORK}/{name}.new", f"{WORK}/{name}.tar.zst")
    archives = state()["archives"]
    archives[name] = dict(sha256=wanted, size=size, in_memory=True)
    state(archives=archives)


def accept(*sums):
    archives = state()["archives"]
    if len(sums) != len(ARCHIVES) or [archives.get(n, {}).get("sha256") for n in ARCHIVES] != list(sums):
        raise Failed("the other side has other archives")
    leave_old()
    state(accepted=True)


# The point of no return.


def chosen_disk(serial):
    """The one disk with this serial number, as the installer of the stick describes it."""
    import disks

    found = [d for d in disks.internal(disks.scan()) if d["serial"] == serial]
    if len(found) != 1 or serial != facts()["serial"]:
        raise Failed(f"{len(found)} disks in this machine have the serial number {serial}")
    return found[0]


def leave():
    """return.sh sees this, and restarts the machine."""
    if not claim("return"):
        raise Failed("the erase has begun")


def ready_to_erase(serial):
    now = state()
    if decided() == "return":
        raise Failed("the old Linux is coming back already")
    if now["phase"] in ("erasing", "done"):
        raise Failed(f"an install runs already: {now['step']}")
    if not now["got"]:
        raise Failed("not everything is in memory yet")
    if not now["archives"].get("first", {}).get("in_memory"):
        raise Failed("the files that come first are not in memory")
    if now["phase"] == "ready" and not now["accepted"]:
        raise Failed("nobody has said that the copy of the files is good")
    enough_memory("the copy of the files")
    leave_old()
    import install

    try:
        # What a failed install has left there.
        install.unmount()
        install.look_once_more(chosen_disk(serial))
    except install.Failed as error:
        raise Failed(str(error).removesuffix(". Nothing was erased") if now["phase"] != "ready" else str(error)) from error


def begin(serial):
    """Again after a lost connection, it changes nothing."""
    if state()["phase"] in ("erasing", "done") or subprocess.run(["systemctl", "is-active", "--quiet", "agos-install.service"]).returncode == 0:
        return
    ready_to_erase(serial)
    state(error="")
    subprocess.run(["systemctl", "reset-failed", "agos-install.service"], capture_output=True)
    run("systemd-run", "--unit=agos-install", "--collect", "--property=OOMScoreAdjust=-900", f"--property=StandardOutput=append:{WORK}/log",
        f"--property=StandardError=append:{WORK}/log", f"--setenv=PATH={os.environ['PATH']}",
        # Everything is here, so it asks no server.
        "--setenv=NIX_CONFIG=substituters =", "--setenv=HOME=/root", f"--property=ExecStopPost={sys.executable} -B {__file__} ended", sys.executable, "-B", __file__, "erase", serial)  # fmt: skip


def ended():
    """Also when something has killed the install, somebody must hear of it."""
    now = state()
    if now["phase"] != "done" and not now["error"]:
        phase = "failed" if decided() == "erase" else now["phase"]
        state(phase=phase, error="the install has ended without a reason. Maybe memory was full")


def restart_after_a_hang(on):
    """As the words for the kernel in system.nix, and its watchdog. Without a system on the disk, a restart would be the end."""
    for name, seconds in (("panic_on_oops", 1), ("softlockup_panic", 1), ("hardlockup_panic", 1), ("panic", 10)):
        with contextlib.suppress(FileNotFoundError), open(f"{KERNEL}/{name}", "w") as file:
            file.write(str(seconds if on else 0))
    subprocess.run(["busctl", "set-property", "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager",
                    "RuntimeWatchdogUSec", "t", "60000000" if on else "0"], capture_output=True)  # fmt: skip


def take_the_disk():
    """The last thing before the first write. See prepare() in install.py."""
    restart_after_a_hang(False)
    state(on_disk=False)
    if not claim("erase"):
        raise Failed("the old Linux is coming back already")
    state(phase="erasing", error="", started=time.time())


def erase(serial):
    """In a unit of its own. Once it has claimed the disk, nothing may restart the machine before the end."""
    try:
        ready_to_erase(serial)
        step("Check the configuration")
        run("agos-install-system", "--check", f"{WORK}/config/config")
    except Exception as error:  # noqa: BLE001 - whatever it was, nothing is erased
        state(error=str(error))
        raise
    os.umask(0o022)
    import install

    note = lambda line: print(line, flush=True)  # noqa: E731
    # Our own boot loader stays until everything is there.
    os.environ["AGOS_BOOT"] = "later"
    for left in (1, 0):
        try:
            shown = chosen_disk(serial)
            install.install(None, {}, shown, step, lambda percent, text: note(f"{percent}% {text}"), note, config=f"{WORK}/config/config", more=more,
                            before_erase=take_the_disk, begun=lambda device: keep_installer(device, shown))  # fmt: skip
            break
        except Exception as error:  # noqa: BLE001 - whatever it was, the disk starts nothing now, so a second try costs nothing
            traceback.print_exc()
            note(f"FAILED: {error}")
            if decided() != "erase":
                # Nothing is written, so the old Linux can come back.
                state(error=str(error))
                raise
            # The installer on the new disk is the way back, and a second try would erase it. So somebody looks first.
            if not left or state()["on_disk"]:
                state(phase="failed", error=str(error))
                raise
            step("Once more, from the start")
    state(phase="done", step="Restart into agOS")
    time.sleep(3)
    run("systemctl", "reboot")


def unescape(name):
    """The bytes of a name that tar has printed."""
    return name.encode("latin-1", "backslashreplace").decode("unicode_escape").encode("latin-1")


def extract(name, home, root):
    """What the new system has at the same place stays. The list says so, as in put-back.sh."""
    done = subprocess.run(["tar", "--extract", "--zstd", f"--file={WORK}/{name}.tar.zst", f"--directory={home}", "--numeric-owner", "--same-owner",
        "--same-permissions", "--acls", "--xattrs", "--xattrs-include=*", "--skip-old-files", "--warning=existing-file", "--quoting-style=escape"],
        env=dict(os.environ, LC_ALL="C"), capture_output=True, text=True, errors="replace")  # fmt: skip
    if done.returncode:
        raise Failed(f"tar: {' / '.join(done.stderr.strip().splitlines()[-4:])}")
    names = [line[5:-24] for line in done.stderr.splitlines() if line.startswith("tar: ") and line.endswith(": skipping existing file")]
    with open(f"{root}/var/lib/agos/not-put-back", "a") as file:
        file.writelines(name + "\n" for name in names if not os.path.isdir(os.path.join(os.fsencode(home), unescape(name))))


def more():
    """What makes it this machine, and the way back to this installer."""
    import install
    import net

    root, home = install.ROOT, f"{install.ROOT}/home/agent"
    net.keep_clock()
    machine, archives = facts(), state()["archives"]
    step("Put the files back")
    os.makedirs(f"{root}/var/lib/agos", exist_ok=True)
    with contextlib.suppress(FileNotFoundError):
        os.remove(f"{root}/var/lib/agos/not-put-back")
    put_servers(root)
    extract("first", home, root)
    everything = archives.get("home", {}).get("in_memory", False)
    if everything:
        extract("home", home, root)
    step("Give it the identity of this machine")
    os.makedirs(f"{root}/etc/ssh", exist_ok=True)
    for name in os.listdir(ADOPTED):
        if name.startswith("ssh_host_"):
            shutil.copyfile(f"{ADOPTED}/{name}", f"{root}/etc/ssh/{name}")
            os.chmod(f"{root}/etc/ssh/{name}", 0o644 if name.endswith(".pub") else 0o600)
    if os.path.exists(f"{ADOPTED}/tailscaled.state"):
        os.makedirs(f"{root}/var/lib/tailscale", mode=0o700, exist_ok=True)
        shutil.copyfile(f"{ADOPTED}/tailscaled.state", f"{root}/var/lib/tailscale/tailscaled.state")
        os.chmod(f"{root}/var/lib/tailscale/tailscaled.state", 0o600)
    with open(f"{root}/var/lib/agos/remote.json", "w") as file:
        json.dump(dict(id=machine["id"], old_user=machine["user"], everything=everything), file)
    if machine["tailnet"]:
        touch(f"{root}/.agos-remote/tailnet")
    # With it, agOS knows that it has to confirm itself.
    touch(f"{root}/.agos-remote/confirm")
    # What is newer than this was made in agOS. See newer().
    touch(f"{root}/var/lib/agos/restored")
    step("Start agOS from the disk")
    run("sync", "-f", root)
    boot_agos(root, machine)
    touch(f"{root}/.agos-remote/installed")
    touch(f"{root}/var/lib/agos/restored")


def boot_agos(root, machine):
    """With BIOS, the disk starts the installer until the menu of agOS has the way back. With UEFI, the new menu comes
    without it, and way_back() adds it at once."""
    run("agos-install-system", "--menu", root)
    way_back(root, machine)
    run("sync", "-f", f"{root}/boot")
    run("agos-install-system", "--start", root)


def touch(path):
    with open(path, "w"):
        pass


EARLY_GRUB = """search --no-floppy --set=root --fs-uuid {boot}
linux /agos-remote/kernel {options}
initrd /agos-remote/initrd
boot
"""
GRUB = """
# agOS installer: begin
menuentry "agOS installer" --id agos-installer {{
  search --no-floppy --set=root --fs-uuid {boot}
  linux /agos-remote/kernel {options}
  initrd /agos-remote/initrd
}}
set agos_starts=0
load_env --file $prefix/agos-starts agos_starts
if [ "$agos_starts" = 2 ]; then
  set agos_starts=1
  save_env --file $prefix/agos-starts agos_starts
elif [ "$agos_starts" = 1 ]; then
  set agos_starts=0
  save_env --file $prefix/agos-starts agos_starts
elif [ "$agos_starts" != ok ]; then
  set default=agos-installer
fi
# agOS installer: end
"""
ENTRY = """title agOS installer
version 0
linux /agos-remote/kernel
initrd /agos-remote/initrd
options {options}
sort-key zz-agos-installer
"""


def uuid_at(place):
    return run("findmnt", "--noheadings", "--output", "UUID", "--mountpoint", place).strip()


def installer_options(root):
    """The words for the kernel that start this installer from the new disk."""
    with open("/proc/cmdline") as file:
        words = [w for w in file.read().split() if not w.startswith(("agos.root=", "agos.fs=", "agos.state=", "agos.recovery", "BOOT_IMAGE=", "initrd="))]
    with open(f"{WORK}/state.tar", "rb") as file:
        digest = hashlib.file_digest(file, "sha256").hexdigest()
    return " ".join([*words, f"agos.state={digest}", f"agos.root={uuid_at(root)}", "agos.fs=xfs", "agos.recovery"])


def keep_installer(device, shown):
    """The first thing on the new disk: this installer, with the keys of the machine, and a boot loader that starts it.
    From here on, a power cut or a hang brings it back, and somebody can log in and go on."""
    import install

    root, firmware = install.ROOT, facts()["firmware"]
    way, boot = f"{root}/.agos-remote", f"{root}/boot"
    step("Keep the installer on the disk")
    os.makedirs(way, mode=0o700, exist_ok=True)
    os.makedirs(f"{boot}/agos-remote", mode=0o700, exist_ok=True)
    shutil.copytree(ADOPTED, f"{way}/identity")
    for name in ("state.tar", "store.squashfs"):
        shutil.copyfile(f"{WORK}/{name}", f"{way}/{name}")
    for name in ("kernel", "initrd"):
        shutil.copyfile(f"{BOOTED}/{name}", f"{boot}/agos-remote/{name}")
    run("sync", "-f", root)
    options = installer_options(root)
    if firmware == "bios":
        # Not in the folder of the menu of agOS: that one takes over when all of it is there.
        run("grub-install", "--target=i386-pc", "--recheck", f"--boot-directory={boot}/agos-remote", device)
        with open(f"{boot}/agos-remote/grub/grub.cfg", "w") as file:
            file.write(EARLY_GRUB.format(boot=uuid_at(boot), options=options))
        run("grub-script-check", f"{boot}/agos-remote/grub/grub.cfg")
    else:
        run("bootctl", f"--esp-path={boot}", "--variables=no", "install")
        # The loader takes the newest entry with this name that has not failed, see way_back().
        with open(f"{boot}/loader/entries/nixos-agos-installer.conf", "w") as file:
            file.write(ENTRY.format(options=options))
        with open(f"{boot}/loader/loader.conf", "w") as file:
            file.write("timeout 0\ndefault nixos-*\n")
    run("sync", "-f", boot)
    if firmware == "uefi":
        old = shown.setdefault("partuuids", [])
        install.with_note(lambda: install.boot_from_disk_next(device, old), print)
        # The entry of now also goes when the last one is made.
        old += run("lsblk", "--noheadings", "--output", "PARTUUID", device).split()
    print(f"The disk could start nothing for {time.time() - state(on_disk=True)['started']:.0f} s", flush=True)
    restart_after_a_hang(True)


# Until agOS has confirmed itself: a start that hangs, or that waits for a person, becomes the next start.
FIRST_STARTS = " panic=10 boot.panic_on_fail systemd.watchdog_sec=60"


def way_back(root, machine):
    """After two starts of an agOS that nobody has reached, the boot loader takes this installer again. See confirm.sh."""
    if machine["firmware"] == "bios":
        run("grub-editenv", f"{root}/boot/grub/agos-starts", "create")
        run("grub-editenv", f"{root}/boot/grub/agos-starts", "set", "agos_starts=2")
        menu = f"{root}/boot/grub/grub.cfg"
        with open(menu) as file:
            # The entry that starts by itself has the profile there, and the older ones have the store.
            lines = [line + FIRST_STARTS * (line.startswith("  linux ") and " init=/nix/" in line) for line in file.read().splitlines()]
        if not any(line.endswith(FIRST_STARTS) for line in lines):
            raise Failed("the menu of GRUB has no entry of agOS")
        with open(f"{menu}.new", "w") as file:
            file.write("\n".join(lines) + "\n" + GRUB.format(boot=uuid_at(f"{root}/boot"), options=installer_options(root)))
        run("grub-script-check", f"{menu}.new")
        os.replace(f"{menu}.new", menu)
    else:
        entries = f"{root}/boot/loader/entries"
        ours = [n for n in os.listdir(entries) if n.startswith("nixos-") and n.endswith("+3.conf")]
        if len(ours) != 1:
            raise Failed(f"systemd-boot has these entries, and not one that counts its starts: {os.listdir(entries)}")
        # The program that wrote the entry of agOS has removed this one.
        with open(f"{entries}/nixos-agos-installer.conf", "w") as file:
            file.write(ENTRY.format(options=installer_options(root)))
        with open(f"{entries}/{ours[0]}") as file:
            lines = [line + FIRST_STARTS * line.startswith("options ") for line in file.read().splitlines()]
        with open(f"{entries}/{ours[0]}", "w") as file:
            file.write("\n".join(lines) + "\n")
        os.rename(f"{entries}/{ours[0]}", f"{entries}/{ours[0][:-7]}+2.conf")


def renew():
    """For the next try. Somebody can have changed the cause of a failure in the program, or in the config."""
    if state()["phase"] not in ("failed", "recovery"):
        raise Failed("this is only for the next try after a failure")
    same = subprocess.run(["diff", "--recursive", "--brief", f"{WORK}/config", f"{WORK}/new/config"], capture_output=True).returncode == 0
    for name in ("program", "config"):
        shutil.rmtree(f"{WORK}/{name}")
        os.rename(f"{WORK}/new/{name}", f"{WORK}/{name}")
    # The one that goes on the disk, see keep_installer().
    os.replace(f"{WORK}/new/state.tar", f"{WORK}/state.tar")
    if not same:
        state(got=False)


def newer():
    """After the way back: the folders with files that are newer than what came back from the old Linux, and how many."""
    mount_old()
    try:
        since = done = os.stat(f"{OLD}/var/lib/agos/restored").st_mtime
        with contextlib.suppress(FileNotFoundError):
            # The rest of the home folder came later, with the times of its files.
            done = os.stat(f"{OLD}/var/lib/agos/put-back").st_mtime
        found = collections.Counter()
        for top in ("home/agent", "srv", "root", "opt", "var/lib/docker/volumes", "var/lib/containers"):
            for folder, inside, names in os.walk(f"{OLD}/{top}"):
                if folder == f"{OLD}/home/agent" and ".cache" in inside:
                    inside.remove(".cache")
                for name in names:
                    info = os.lstat(f"{folder}/{name}")
                    if info.st_ctime > done or info.st_mtime > since:
                        parts = os.path.relpath(f"{folder}/{name}", f"{OLD}/{top}").split("/")
                        found["/".join(["~" if top == "home/agent" else f"/{top}", *parts[:2]])] += 1
    finally:
        leave_old()
    print(json.dumps(found.most_common()))


def start_agos():
    """The disk has a good agOS, and only this installer is in its way."""
    now = state()
    if now["phase"] != "recovery" or now["cut_off"]:
        raise Failed("there is no agOS that could start")
    leave_old()
    found = json.loads(run("lsblk", "--json", "--list", "--output", "PATH,LABEL", chosen_disk(facts()["serial"])["path"]))["blockdevices"]
    labels = {one["label"]: one["path"] for one in found}
    with mounted(labels["agos-root"]) as root:
        with contextlib.suppress(FileNotFoundError):
            os.remove(f"{root}/.agos-remote/unreached")
    # As in confirm.sh. An agOS that nobody has reached gets its two starts again.
    with mounted(labels.get("agos-boot") or labels["AGOS-BOOT"]) as boot:
        if os.path.exists(f"{boot}/grub/agos-starts"):
            run("grub-editenv", f"{boot}/grub/agos-starts", "set", f"agos_starts={'ok' if now['used'] else 2}")
        else:
            for name in os.listdir(f"{boot}/loader/entries"):
                if name.startswith("nixos-") and "+" in name:
                    os.rename(f"{boot}/loader/entries/{name}", f"{boot}/loader/entries/{name.rpartition('+')[0]}{'' if now['used'] else '+2'}.conf")
    run("systemd-run", "--on-active=2", "systemctl", "reboot")
    # It still answers for some seconds, and must not say that it waits here for somebody.
    state(phase="done")
    step("Start agOS again")


@contextlib.contextmanager
def mounted(device):
    place = "/run/agos-disk"
    os.makedirs(place, exist_ok=True)
    run("mount", device, place)
    try:
        yield place
    finally:
        run("umount", place)


def watch():
    last = None
    with open(f"{KERNEL}/random/boot_id") as file:
        boot = file.read().strip()
    while True:
        if not RECOVERY:
            with open("/proc/uptime") as up, open(f"{WORK}/alive.new", "w") as file:
                file.write(up.read().split(".")[0])
            os.replace(f"{WORK}/alive.new", f"{WORK}/alive")
        now = state()
        now.update(recovery=RECOVERY, id=facts()["id"], boot=boot)
        # Also without a change: it finds out that nobody listens any more.
        print(json.dumps(now) if now != last else "", flush=True)
        last = now
        time.sleep(2)


def main():
    commands = dict(early=early, adopt=adopt, watch=watch, get=get, pack=pack, put=put, accept=accept, leave=leave, install=begin, erase=erase, ended=ended,
                    renew=renew, newer=newer, **{"start-agos": start_agos})  # fmt: skip
    if len(sys.argv) < 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    try:
        commands[sys.argv[1]](*sys.argv[2:])
    except (Failed, OSError, subprocess.SubprocessError) as error:
        print(f"FAILED: {error}", file=sys.stderr, flush=True)
        sys.exit(1)


if __name__ == "__main__":
    os.umask(0o077)
    main()
