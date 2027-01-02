"""One box: how it starts, what it shares with the machine, and how nothing of it stays."""

import contextlib
import fcntl
import json
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import time
import zlib

from screen import Failed

IDLE = 30 * 60
UID = os.getuid()
# A program that a service starts does not always have these two. Podman needs newuidmap and rm.
RUNTIME = os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{UID}")
os.environ["PATH"] = f"/run/wrappers/bin:@coreutils@:{os.environ.get('PATH', '')}:/run/current-system/tools/bin"
LOCKS = f"{RUNTIME}/agos-box"
BASE = os.path.expanduser("~/.local/share/agos-box")
PROFILES = os.path.expanduser("~/.local/share/agos-box-profiles")
LIVE = f"{BASE}/live"
SKELETON = "@skeleton@"
HOME = "/home/box"
# The caches of the machine. So a second box downloads nothing again.
CACHES = [".npm", ".cache/electron", ".cache/ms-playwright", ".cache/nix", ".cache/pip", ".cache/uv"]
# All of its files are in folders of our own. So "podman rm -af" and "podman system reset" of an agent do
# not find the boxes, and do not delete what a running box needs.
PODMAN = ["@coreutils@/env", f"XDG_RUNTIME_DIR={LOCKS}/podman", "@podman@", "--root", f"{BASE}/storage"]


def quiet(*command):
    return subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace")


def systemctl(*args):
    return quiet("@systemd@/systemctl", "--user", *args)


def slice_swap_max():
    """Read MemorySwapMax from user.slice so boxes follow the machine's swap limit."""
    with contextlib.suppress(OSError), open("/sys/fs/cgroup/user.slice/memory.swap.max") as file:
        value = file.read().strip()
        if value == "max":
            return "infinity"
        if value.isdigit():
            return value
    shown = quiet("@systemd@/systemctl", "show", "-P", "MemorySwapMax", "user.slice").stdout.strip()
    if shown == "infinity" or shown.isdigit():
        return shown
    raise Failed("could not read MemorySwapMax from user.slice")


@contextlib.contextmanager
def locked(path, wait=True):
    """Holds a lock file that its owner may delete. Gives False when somebody has it and wait is off."""
    while True:
        with open(path, "a") as file:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
            except BlockingIOError:
                yield False
                return
            # Somebody can delete the file while we wait. Then the next one makes a new file.
            if os.path.exists(path) and os.path.samestat(os.stat(path), os.fstat(file.fileno())):
                yield True
                return


def prepare():
    """After a start of the machine, nothing of an old box runs, and a power cut can have damaged
    its files. So the first use throws all of it away."""
    if not os.path.isdir(RUNTIME):
        raise Failed(f"there is no {RUNTIME}. Boxes need a systemd user session: loginctl enable-linger")
    ready = f"{LOCKS}/ready"
    if os.path.exists(ready):
        return
    os.makedirs(f"{LOCKS}/podman", mode=0o700, exist_ok=True)
    with locked(f"{LOCKS}/prepare"):
        if os.path.exists(ready):
            return
        if os.path.exists(BASE):
            # Some files belong to other users of the box.
            deleted = quiet(*PODMAN, "unshare", "rm", "-rf", BASE)
            if os.path.exists(f"{BASE}/storage/overlay-containers"):
                raise Failed(f"cannot delete the old {BASE}: {deleted.stderr.strip()}")
            shutil.rmtree(BASE, ignore_errors=True)
        os.makedirs(LIVE, mode=0o700)
        open(ready, "w").close()


def profile_environment(system):
    # Pass one argument per value. An env-file cannot represent a quoted value with line breaks.
    profile = os.path.join(system, "home/shell/box.json")
    if not os.path.isfile(profile):
        return
    with open(profile, encoding="utf-8") as file:
        values = json.load(file)
    if "PATH" in values:
        with open("@environment@", encoding="utf-8") as file:
            path = next(line.removeprefix("PATH=").rstrip("\n") for line in file if line.startswith("PATH="))
        values["PATH"] += ":" + path
    for name, value in values.items():
        yield "--env"
        yield f"{name}={value}"


def root_folder():
    """Podman writes into the skeleton, so it cannot stay in the Nix store. One copy is for all boxes."""
    copy = f"{BASE}/{os.path.basename(SKELETON)}"
    if not os.path.exists(copy):
        new = f"{copy}.{os.getpid()}"
        shutil.copytree(SKELETON, new, symlinks=True)
        for folder, _, files in os.walk(new):
            for path in (folder, *(f"{folder}/{file}" for file in files)):
                if not os.path.islink(path):
                    os.chmod(path, os.stat(path).st_mode | 0o200)
        try:
            os.rename(new, copy)
        except OSError:  # another box was faster
            shutil.rmtree(new)
    return copy


def check_profile(profile):
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,32}", profile):
        raise Failed("a profile name has 1 to 32 letters, digits, _ or -")
    return profile


def active_profile(box):
    with contextlib.suppress(OSError), open(f"{box.dir}/profile") as file:
        return file.read().strip()
    return ""


class Box:
    def __init__(self, name, folder=None):
        self.name = name
        self.folder = folder
        self.dir = f"{LIVE}/{name}"
        self.unit = f"agos-box-{name}.service"
        # Disjoint prefixes so a box named "<x>-adb" or "<x>-usbmux" cannot collide with bridges of "<x>".
        self.adb_unit = f"agos-adb-{name}.service"
        self.usbmux_unit = f"agos-usbmux-{name}.service"
        self.screen = f"{self.dir}/x/X1"

    @classmethod
    def here(cls, extra):
        """The box of the Git worktree that we are in. An extra name gives a second one."""
        if extra and not re.fullmatch(r"[A-Za-z0-9-]{1,20}", extra):
            raise Failed("a name has 1 to 20 letters, digits or -")
        folder = os.path.realpath(os.getcwd())
        while not os.path.exists(f"{folder}/.git"):
            if folder == "/":
                if extra:
                    return cls(extra)
                raise Failed("this folder is in no Git worktree. Go to one, or use --name NAME for a box without files")
            folder = os.path.dirname(folder)
        short = re.sub(r"[^A-Za-z0-9]+", "-", os.path.basename(folder)).strip("-")[:20]
        name = f"{short}-{zlib.crc32(os.fsencode(folder)):08x}"
        return cls(f"{name}-{extra}" if extra else name, folder)

    def lock(self, wait=True):
        return locked(f"{LOCKS}/{self.name}.lock", wait)

    def alive(self):
        """Its screen answers. The box ends when the screen does."""
        with socket.socket(socket.AF_UNIX) as probe:
            try:
                probe.connect(self.screen)
            except OSError:
                return False
        return True

    def devices(self):
        """The normalized opt-in host device specs persisted for this box."""
        try:
            with open(f"{self.dir}/devices") as file:
                return tuple(line.strip() for line in file if line.strip())
        except OSError:
            return ()

    def _device_args(self, devices):
        """Validates opt-in devices on the host and returns (podman_args, specs, bridges)."""
        args = []
        specs = []
        bridges = []
        keep_groups = False
        for device in devices:
            if device == "kvm":
                if not os.path.exists("/dev/kvm"):
                    raise Failed("cannot pass --device kvm: /dev/kvm does not exist on this machine")
                if not os.access("/dev/kvm", os.R_OK | os.W_OK):
                    raise Failed("cannot pass --device kvm: no read/write access to /dev/kvm (add user to group kvm)")
                args += ["--device", "/dev/kvm"]
                specs.append("kvm")
                keep_groups = True
            elif device == "gpu":
                if not os.path.isdir("/dev/dri"):
                    raise Failed("cannot pass --device gpu: /dev/dri does not exist on this machine")
                args += ["--device", "/dev/dri"]
                specs.append("gpu")
                keep_groups = True
            elif device == "usbmux":
                sock = next((p for p in ("/run/usbmuxd", "/var/run/usbmuxd")
                             if os.path.exists(p) and stat.S_ISSOCK(os.stat(p).st_mode)), None)
                if not sock:
                    raise Failed("cannot pass --device usbmux: /run/usbmuxd socket not found (attach an iOS device or start usbmuxd)")
                target = f"UNIX-CONNECT:{sock}"
                bridge_sock = f"{self.dir}/usbmuxd.sock"
                args += ["--volume", f"{bridge_sock}:/run/usbmuxd"]
                specs.append(f"usbmux={target}")
                bridges.append((self.usbmux_unit, "usbmux", bridge_sock, target))
            elif device == "adb":
                raw = os.environ.get("ADB_SERVER_SOCKET", "tcp:127.0.0.1:5037")
                if raw.startswith(("localfilesystem:", "unix:")):
                    path = raw.split(":", 1)[1]
                    if not path:
                        raise Failed(f"invalid ADB_SERVER_SOCKET {raw!r}: missing socket path")
                    target = f"UNIX-CONNECT:{path}"
                elif raw.startswith("tcp:"):
                    rest = raw[4:]
                    host, port = rest.rsplit(":", 1) if ":" in rest else ("127.0.0.1", rest)
                    if not port.isdigit() or not (1 <= int(port) <= 65535):
                        raise Failed(f"invalid ADB_SERVER_SOCKET {raw!r}: bad TCP port")
                    host = host.strip("[]")
                    target = f"TCP6:[{host}]:{port}" if ":" in host else f"TCP:{host}:{port}"
                else:
                    raise Failed(f"unsupported ADB_SERVER_SOCKET {raw!r}: expected tcp:HOST:PORT or localfilesystem:PATH")
                args += ["--env", "ADB_SERVER_SOCKET=localfilesystem:/run/box/adb.sock"]
                specs.append(f"adb={target}")
                bridges.append((self.adb_unit, "adb", f"{self.dir}/adb.sock", target))
            else:
                raise Failed(f"unknown device {device!r}: expected kvm, gpu, usbmux or adb")
        if keep_groups:
            args.append("--group-add=keep-groups")
        return args, tuple(specs), bridges

    def _start_bridge(self, unit, label, sock, target):
        bridge = quiet(
            "@systemd@/systemd-run", "--user", "--quiet", "--collect",
            f"--unit={unit}", "--slice=agos-box.slice", "--expand-environment=no",
            f"--description={label.upper()} bridge for {self.folder or self.name}",
            "-p", f"PartOf={self.unit}", "-p", "MemoryMax=64M", "-p", "TimeoutStopSec=3",
            "@tools@/socat", f"UNIX-LISTEN:{sock},fork,mode=0600,unlink-early", target)
        if bridge.returncode != 0:
            raise Failed(f"could not start {label} bridge:\n{bridge.stderr.strip()}")
        deadline = time.monotonic() + 2.0
        while not os.path.exists(sock):
            if time.monotonic() >= deadline or systemctl("is-active", "--quiet", unit).returncode != 0:
                raise Failed(f"the {label} bridge did not create {sock}")
            time.sleep(0.01)

    def ensure(self, memory=None, devices=(), profile=None):
        """Starts it when it is not there. Says whether it did."""
        if profile is not None:
            check_profile(profile)
        devices = tuple(dict.fromkeys(devices))
        prepare()
        # Validate before creating a lock file when no box is running yet (S8.5).
        if devices and not self.alive():
            self._device_args(devices)
        with self.lock():
            new = not self.alive()
            if new:
                try:
                    self.start(memory or "2G", devices=devices, profile=profile)
                except BaseException:
                    if not os.path.exists(self.dir):
                        with contextlib.suppress(FileNotFoundError):
                            os.remove(f"{LOCKS}/{self.name}.lock")
                    raise
            else:
                if profile is not None:
                    current = active_profile(self)
                    if current != profile:
                        raise Failed(
                            f"box {self.name} is running with profile {current or 'ephemeral'!r}, "
                            f"not {profile!r}. Run 'agos box rm' first or use --name"
                        )
                if devices:
                    _, requested, _ = self._device_args(devices)
                    current = set(self.devices())
                    missing = [device for device, spec in zip(devices, requested) if spec not in current]
                    if missing:
                        flags = " ".join(f"--device {device}" for device in missing)
                        raise Failed(
                            f"the box is already running without {flags} (or with a different target). "
                            "Run 'agos box rm' first, or use --name NAME")
                if memory:
                    systemctl("set-property", "--runtime", self.unit, f"MemoryMax={memory}")
            self.touch()
        return new

    def touch(self):
        with contextlib.suppress(FileNotFoundError):  # somebody removed the box
            os.utime(f"{self.dir}/used")

    def start(self, memory, devices=(), profile=None):
        if profile is not None:
            check_profile(profile)
            with locked(f"{LOCKS}/profile_{profile}.lock"):
                return self._start_unlocked(memory, devices=devices, profile=profile)
        return self._start_unlocked(memory, devices=devices, profile=None)

    def _start_unlocked(self, memory, devices=(), profile=None):
        if profile is not None:
            for other in boxes():
                if other.name != self.name and active_profile(other) == profile and other.alive():
                    raise Failed(f"profile {profile!r} is already in use by box {other.name}")
        device_args, specs, bridges = self._device_args(devices)
        if os.path.exists(self.dir):  # it ended without us
            self.stop()
        try:
            os.makedirs(f"{self.dir}/x")
            os.makedirs(f"{self.dir}/nix")
            open(f"{self.dir}/used", "w").close()
            with open(f"{self.dir}/folder", "w") as file:
                file.write(self.folder or "")
            if specs:
                with open(f"{self.dir}/devices", "w") as file:
                    file.write("\n".join(specs) + "\n")
            extra_unit = []
            for unit, label, sock, target in bridges:
                self._start_bridge(unit, label, sock, target)
                extra_unit += ["-p", f"ExecStopPost=-@systemd@/systemctl --user stop {unit}"]
            # The Nix daemon of the machine installs for the box, and deletes what no profile names. It finds
            # the profiles of the box at the same path outside, until the box is gone.
            same = ["/nix/var/nix/daemon-socket", f"{self.dir}/nix", *self.git_folders()]
            mounts = ["/nix/store:/nix/store:ro", f"{self.dir}:/run/box", f"{self.dir}/x:/tmp/.X11-unix",
                      *(f"{path}:{path}" for path in same)]
            if profile is not None:
                profile_dir = f"{PROFILES}/{profile}"
                os.makedirs(profile_dir, mode=0o700, exist_ok=True)
                for lock_file in ("SingletonLock", "SingletonCookie", "SingletonSocket"):
                    with contextlib.suppress(FileNotFoundError):
                        os.unlink(f"{profile_dir}/{lock_file}")
                with open(f"{self.dir}/profile", "w") as file:
                    file.write(profile)
                mounts.append(f"{profile_dir}:{HOME}/.config/chromium-box")
            for cache in CACHES:
                outside = os.path.expanduser(f"~/{cache}")
                os.makedirs(outside, exist_ok=True)
                mounts.append(f"{outside}:{HOME}/{cache}")
            log = f"append:{self.dir}/log"
            system = os.path.realpath("/run/current-system")
            # A unit of its own, so it goes on when the program that started the agent ends. It counts as
            # started when start.sh says so. All of the box is in its control group, also Podman's helpers.
            started = quiet(
                "@systemd@/systemd-run", "--user", "--quiet", "--collect", f"--unit={self.unit}", "--slice=agos-box.slice",
                "--expand-environment=no", "--setenv=PATH", f"--description=Box for {self.folder or self.name}",
                "-p", "Type=notify", "-p", "NotifyAccess=all", "-p", "Delegate=yes", "-p", "KillMode=mixed",
                "-p", f"MemoryMax={memory}", "-p", f"MemorySwapMax={slice_swap_max()}", "-p", "TimeoutStartSec=20", "-p", "TimeoutStopSec=5",
                "-p", f"StandardOutput={log}", "-p", f"StandardError={log}",
                # Also after a failure: Podman keeps a mount of a box that did not start.
                "-p", f"ExecStopPost={' '.join(PODMAN)} rm --force --ignore --time 0 {self.name}",
                *extra_unit,
                *PODMAN, "run", "--detach", "--replace", "--name", self.name, "--hostname", "box",
                f"--hosts-file={system}/etc/hosts",
                "--log-driver=passthrough", "--sdnotify=container", "--cgroups=split", "--init", "--shm-size=256m",
                "--userns=keep-id:uid=1000,gid=100", "--env-file=@environment@",
                *profile_environment(system),
                # Nix keeps what the environment of a running program names. So an update and a cleanup of the
                # machine do not delete the system that this box started from.
                "--env", f"AGOS_SYSTEM={system}", "--env", f"NIX_STATE_HOME={self.dir}/nix",
                *device_args,
                *(arg for mount in mounts for arg in ("--volume", mount)),
                "--rootfs", f"{root_folder()}:O", "/start")
            if started.returncode != 0:
                with contextlib.suppress(OSError), open(f"{self.dir}/log", errors="replace") as file:
                    started.stderr += "".join(line for line in file.readlines()[-20:] if line.strip() != self.name)
                raise Failed(f"the box did not start:\n{started.stderr.strip()}")
            with open(f"{self.dir}/group", "w") as file:
                file.write(systemctl("show", "--value", "--property=ControlGroup", self.unit).stdout.strip())
        except BaseException:
            self.end()
            raise

    def git_folders(self):
        """What Git needs: the worktree, the .git of the main one if this is another, and who you are."""
        def git(*args):
            return quiet("env", "git", "-C", self.folder, *args).stdout.strip()

        if not self.folder:
            return []
        for key in ("user.name", "user.email"):
            value = git("config", key)
            if value:
                git("config", "--file", f"{self.dir}/gitconfig", key, value)
        shared = git("rev-parse", "--path-format=absolute", "--git-common-dir")
        outside = shared and not f"{shared}/".startswith(f"{self.folder}/")
        return [self.folder, *([shared] if outside else [])]

    def _forward_units(self):
        if not os.path.isdir(self.dir):
            return []
        units = []
        for entry in os.listdir(self.dir):
            if entry.startswith("fwd-") and entry.endswith(".port"):
                port = entry[4:-5]
                if port.isdigit():
                    units.append(f"agos-box-fwd-{self.name}-{port}.service")
            elif entry.startswith("fwds-") and entry.endswith(".port"):
                rest = entry[5:-5]
                port, sep, pid = rest.partition("-")
                if sep and port.isdigit() and pid.isdigit():
                    units.append(f"agos-box-fwds-{self.name}-{port}-{pid}.service")
        return units

    def _has_active_forward_connections(self):
        """True if any socat forwarder for this box has a forked child (an open client/CDP connection)."""
        pids = set()
        for unit in self._forward_units():
            raw = systemctl("show", "--value", "--property=MainPID", unit).stdout.strip()
            if raw.isdigit() and int(raw) > 0:
                pids.add(int(raw))
        if not pids:
            return False
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            try:
                with open(f"/proc/{entry}/stat") as file:
                    after = file.read().rsplit(")", 1)[1].split()
                if len(after) >= 2 and int(after[1]) in pids:
                    return True
            except (OSError, IndexError, ValueError):
                continue
        return False

    def _stop_forwards(self):
        units = self._forward_units()
        if units:
            systemctl("stop", *units)

    def _stop_persistent_browser(self):
        """Gives Chromium a moment to flush cookies and storage on persistent profiles."""
        if not active_profile(self) or not self.alive():
            return
        script = (
            'pids=""; '
            'for p in /proc/[0-9]*; do '
            '  [ -r "$p/cmdline" ] || continue; '
            '  case $(readlink "$p/exe" 2>/dev/null) in */chromium) ;; *) continue ;; esac; '
            '  case $(tr "\\0" " " <"$p/cmdline") in *--type=*) continue ;; esac; '
            '  pid=${p##*/}; pids="$pids $pid"; kill -TERM "$pid" 2>/dev/null || true; '
            'done; '
            '[ -n "$pids" ] || exit 0; '
            'for _ in $(seq 30); do '
            '  alive=0; '
            '  for pid in $pids; do kill -0 "$pid" 2>/dev/null && { alive=1; break; }; done; '
            '  [ "$alive" -eq 0 ] && break; '
            '  sleep 0.1; '
            'done'
        )
        quiet(*self.exec(), "sh", "-c", script)

    def stop(self):
        """Ends the box and deletes all of it. The caller has the lock."""
        self._stop_persistent_browser()
        specs = self.devices()
        has_adb = any(spec == "adb" or spec.startswith("adb=") for spec in specs)
        has_usbmux = any(spec == "usbmux" or spec.startswith("usbmux=") for spec in specs)
        systemctl("stop", self.unit)
        self._stop_forwards()
        if has_adb:
            systemctl("stop", self.adb_unit)
        if has_usbmux:
            systemctl("stop", self.usbmux_unit)
        if os.path.exists(f"{BASE}/storage"):
            quiet(*PODMAN, "rm", "--force", "--ignore", "--time", "0", self.name)
        shutil.rmtree(self.dir, ignore_errors=True)

    def end(self):
        """The same, and no start follows, so its lock goes too."""
        self.stop()
        with contextlib.suppress(FileNotFoundError):
            os.remove(f"{LOCKS}/{self.name}.lock")

    def remove(self):
        with self.lock():
            self.end()

    def finished(self):
        """Nobody needs it any more: its worktree is gone, or the last use was long ago."""
        if not self.alive() or self.folder and not os.path.exists(f"{self.folder}/.git"):
            return True
        with open(f"{self.dir}/used") as used:
            try:
                fcntl.flock(used, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            if time.time() - os.fstat(used.fileno()).st_mtime <= IDLE:
                return False
            return not self._has_active_forward_connections()

    @contextlib.contextmanager
    def in_use(self):
        """A command that runs for hours is a use for all of that time."""
        with open(f"{self.dir}/used") as used:
            fcntl.flock(used, fcntl.LOCK_SH)
            yield
        self.touch()

    def exec(self, root=False, tty=False):
        here = os.path.realpath(os.getcwd())
        inside = self.folder and f"{here}/".startswith(f"{self.folder}/")
        return [*PODMAN, "exec", "--interactive", "--workdir", here if inside else HOME,
                *(["--user", "0:0", "--env", "HOME=/root"] if root else []), *(["--tty"] if tty else []), self.name]

    def memory(self):
        """How many MB it uses, how many it may use, and how many programs ended because that was not enough."""
        def read(name):
            with open(f"{self.dir}/group") as group, open(f"/sys/fs/cgroup{group.read()}/memory.{name}") as file:
                return file.read()

        killed = re.search(r"^oom_kill (\d+)", read("events"), re.MULTILINE)
        return int(read("current")) >> 20, int(read("max")) >> 20, int(killed[1])

    def run(self, command, root=False):
        """Runs a command in the box and gives its exit code."""
        sys.stdout.flush()
        before = self.memory()[2]
        code = subprocess.run([*self.exec(root, sys.stdin.isatty() and sys.stdout.isatty()), *command]).returncode
        if code != 0:
            with self.lock():  # who ends the box has it, so now that is done
                if not self.alive():
                    self.end()
                    raise Failed("the box ended before the command did. The next command starts a new box")
                _, most, killed = self.memory()
            if killed > before:
                print(f"agos box: a program ended because the box has only {most} MB of memory. "
                      f"For more: agos box run --memory {most // 512 + 1}G -- COMMAND", file=sys.stderr)
        return code

    def launch(self, command, name=None, root=False):
        """Starts a command in the box and does not wait for it. Its output goes to a file outside."""
        log = re.sub(r"[^A-Za-z0-9.-]+", "-", os.path.basename(name or command[0])) + ".log"
        script = 'log=$1; shift; command -v "$1" >/dev/null || { echo "there is no $1 in the box"; exit 127; }; '
        done = quiet(*self.exec(root), "sh", "-c", script + 'setsid --fork "$@" >"$log" 2>&1 </dev/null', "sh",
                     f"/run/box/{log}", *command)
        if done.returncode != 0:
            raise Failed((done.stdout + done.stderr).strip())
        return f"started. Its output is in {self.dir}/{log}"

    def shot(self, file=None):
        """Writes a picture of the screen, and gives its path."""
        file = os.path.abspath(file or f"{self.dir}/shot.png")
        # From outside, through the socket of the screen: "podman exec" alone needs three times as long.
        done = subprocess.run(["@tools@/scrot", "--silent", "--overwrite", file], env={**os.environ, "DISPLAY": self.screen},
                              capture_output=True, text=True, errors="replace")
        if done.returncode != 0 or not os.path.exists(file):
            raise Failed(f"no picture: {done.stderr.strip()}")
        if os.path.exists(f"{self.dir}/record"):
            import record
            record.shot(self)
        return file

    def watch(self, stay=False):
        """Shows the screen to a person, who can also use its mouse and keyboard."""
        if stay:
            print("The screen is open. Ctrl+C ends this, and the box goes on.", flush=True)
            while self.alive():
                time.sleep(5)
        elif os.environ.get("DISPLAY") and shutil.which("vncviewer"):
            subprocess.run(["vncviewer", f"{self.dir}/vnc"])
        else:
            print(f"""On your computer, run this, and leave it open:
  ssh -tL 5901:{self.dir}/vnc {os.environ.get("USER", "agent")}@{os.uname().nodename} agos-box watch --stay {self.name}
Then open localhost:5901 in a VNC viewer: vncviewer localhost:5901""")


def boxes():
    found = []
    for name in sorted(os.listdir(LIVE)) if os.path.isdir(LIVE) else []:
        with contextlib.suppress(OSError), open(f"{LIVE}/{name}/folder") as file:
            found.append(Box(name, file.read()))
    return found


def clean():
    """A timer runs this every few minutes."""
    prepare()
    for box in boxes():
        with box.lock(wait=False) as free:
            if free and box.finished():
                box.end()
