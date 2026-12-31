"""agos box: a small agOS with a screen of its own, to try things in.

Each Git worktree has one box. The first command starts it, in about a second. Install and break
what you want: only the worktree is shared with the machine, at the same path. The box ends with its
worktree, or 30 minutes after its last use.
"""

import argparse
import contextlib
import fcntl
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import zlib

IDLE = 30 * 60
UID = os.getuid()
# A program that a service starts does not always have these two. Podman needs newuidmap and rm.
RUNTIME = os.environ.setdefault("XDG_RUNTIME_DIR", f"/run/user/{UID}")
os.environ["PATH"] = f"/run/wrappers/bin:@coreutils@:{os.environ.get('PATH', '')}"
LOCKS = f"{RUNTIME}/agos-box"
BASE = os.path.expanduser("~/.local/share/agos-box")
LIVE = f"{BASE}/live"
SKELETON = "@skeleton@"
# A storage of its own: "podman rm -af" and "podman system reset" of an agent do not find the boxes.
PODMAN = ["@podman@", "--root", f"{BASE}/storage", "--runroot", f"{LOCKS}/podman", "--tmpdir", f"{LOCKS}/tmp"]


class Failed(Exception):
    """A message for the agent, without a stack trace."""


def quiet(*command):
    return subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace")


def systemctl(*args):
    return quiet("@systemd@/systemctl", "--user", *args)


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
    os.makedirs(LOCKS, mode=0o700, exist_ok=True)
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


class Box:
    def __init__(self, name, folder=None):
        self.name = name
        self.folder = folder
        self.dir = f"{LIVE}/{name}"
        self.unit = f"agos-box-{name}.service"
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

    def ensure(self, memory=None):
        prepare()
        with self.lock():
            if not self.alive():
                self.start(memory or "2G")
            elif memory:
                systemctl("set-property", "--runtime", self.unit, f"MemoryMax={memory}")
            self.touch()

    def touch(self):
        with contextlib.suppress(FileNotFoundError):  # somebody removed the box
            os.utime(f"{self.dir}/used")

    def start(self, memory):
        if os.path.exists(self.dir):  # it ended without us
            self.stop()
        os.makedirs(f"{self.dir}/x")
        open(f"{self.dir}/used", "w").close()
        with open(f"{self.dir}/folder", "w") as file:
            file.write(self.folder or "")
        mounts = ["/nix/store:/nix/store:ro", f"{self.dir}:/run/box", f"{self.dir}/x:/tmp/.X11-unix"]
        if self.folder:
            mounts.append(f"{self.folder}:{self.folder}")
        log = f"append:{self.dir}/log"
        # A unit of its own, so it goes on when the program that started the agent ends. It counts as
        # started when start.sh says so. All of the box is in its control group, also Podman's helpers.
        started = quiet(
            "@systemd@/systemd-run", "--user", "--quiet", "--collect", f"--unit={self.unit}", "--slice=agos-box.slice",
            "--expand-environment=no", "--setenv=PATH", f"--description=Box for {self.folder or self.name}",
            "-p", "Type=notify", "-p", "NotifyAccess=all", "-p", "Delegate=yes", "-p", "KillMode=mixed",
            "-p", f"MemoryMax={memory}", "-p", "MemorySwapMax=1G", "-p", "TimeoutStartSec=20", "-p", "TimeoutStopSec=5",
            "-p", f"StandardOutput={log}", "-p", f"StandardError={log}",
            # Also after a failure: Podman keeps a mount of a box that did not start.
            "-p", f"ExecStopPost={' '.join(PODMAN)} rm --force --ignore --time 0 {self.name}",
            *PODMAN, "run", "--detach", "--replace", "--name", self.name, "--hostname", "box",
            "--log-driver=passthrough", "--sdnotify=container", "--cgroups=split", "--init", "--shm-size=256m",
            "--userns=keep-id:uid=1000,gid=100", "--env-file=@environment@",
            "--env", f"AGOS_SYSTEM={os.path.realpath('/run/current-system')}",
            *(arg for mount in mounts for arg in ("--volume", mount)),
            "--rootfs", f"{root_folder()}:O", "/start")
        if started.returncode != 0:
            with contextlib.suppress(OSError), open(f"{self.dir}/log", errors="replace") as file:
                started.stderr += "".join(line for line in file.readlines()[-20:] if line.strip() != self.name)
            self.stop()
            raise Failed(f"the box did not start:\n{started.stderr.strip()}")

    def stop(self):
        """Ends the box and deletes all of it. The caller has the lock."""
        systemctl("stop", self.unit)
        if os.path.exists(f"{BASE}/storage"):
            quiet(*PODMAN, "rm", "--force", "--ignore", "--time", "0", self.name)
        shutil.rmtree(self.dir, ignore_errors=True)

    def remove(self):
        with self.lock():
            self.stop()
            os.remove(f"{LOCKS}/{self.name}.lock")

    def finished(self):
        """Nobody needs it any more: its worktree is gone, or the last use was long ago."""
        if not self.alive() or self.folder and not os.path.exists(f"{self.folder}/.git"):
            return True
        with open(f"{self.dir}/used") as used:
            try:
                fcntl.flock(used, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            return time.time() - os.fstat(used.fileno()).st_mtime > IDLE

    @contextlib.contextmanager
    def in_use(self):
        """A command that runs for hours is a use for all of that time."""
        with open(f"{self.dir}/used") as used:
            fcntl.flock(used, fcntl.LOCK_SH)
            yield
        self.touch()

    def run(self, command, root=False, detach=False):
        """Runs a command in the box and gives its exit code."""
        here = os.path.realpath(os.getcwd())
        inside = self.folder and f"{here}/".startswith(f"{self.folder}/")
        args = [*PODMAN, "exec", "--interactive", "--workdir", here if inside else "/home/agent"]
        if root:
            args += ["--user", "0:0", "--env", "HOME=/root"]
        if detach:
            log = re.sub(r"[^A-Za-z0-9.-]+", "-", os.path.basename(command[0])) + ".log"
            script = 'log=$1; shift; command -v "$1" >/dev/null || { echo "agos box: there is no $1 in the box" >&2; exit 127; }; '
            args += [self.name, "sh", "-c", script + 'setsid --fork "$@" >"$log" 2>&1 </dev/null', "sh", f"/run/box/{log}", *command]
        else:
            args += ["--tty"] if sys.stdin.isatty() and sys.stdout.isatty() else []
            args += [self.name, *command]
        sys.stdout.flush()
        with self.in_use():
            status = subprocess.run(args).returncode
        if detach and status == 0:
            print(f"started. Its output is in {self.dir}/{log}")
        return status

    def shot(self, file=None):
        """Writes a picture of the screen, and gives its path."""
        file = os.path.abspath(file or f"{self.dir}/shot.png")
        # From outside, through the socket of the screen: "podman exec" alone needs three times as long.
        done = subprocess.run(["@tools@/scrot", "--silent", "--overwrite", file], env={**os.environ, "DISPLAY": self.screen},
                              capture_output=True, text=True, errors="replace")
        if done.returncode != 0 or not os.path.exists(file):
            raise Failed(f"no picture: {done.stderr.strip()}")
        return file


def size(text):
    """With a few MB, a box only moves memory to the swap and back, and the whole machine waits."""
    number = re.fullmatch(r"([0-9]+)([MG])", text)
    if not number or int(number[1]) * (1 if number[2] == "M" else 1024) < 256:
        raise argparse.ArgumentTypeError("the least is 256M. Write it like 512M or 4G")
    return text


def boxes():
    found = []
    for name in sorted(os.listdir(LIVE)) if os.path.isdir(LIVE) else []:
        with contextlib.suppress(OSError), open(f"{LIVE}/{name}/folder") as file:
            found.append(Box(name, file.read()))
    return found


def show():
    prepare()
    found = boxes()
    if not found:
        print("no boxes")
    for box in found:
        with contextlib.suppress(OSError):
            minutes = int(time.time() - os.stat(f"{box.dir}/used").st_mtime) // 60
            memory = systemctl("show", "--value", "--property=MemoryCurrent", box.unit).stdout.strip()
            memory = f"{int(memory) // 2**20} MB" if memory.isdigit() else "ended"
            print(f"{box.name}\t{memory}\tused {minutes} min ago\t{box.folder or '-'}")


def clean():
    """A timer runs this every few minutes."""
    prepare()
    for box in boxes():
        with box.lock(wait=False) as free:
            if free and box.finished():
                box.stop()
                os.remove(f"{LOCKS}/{box.name}.lock")


def main():
    parser = argparse.ArgumentParser(prog="agos box", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--name", help="a second box for this worktree, or a box without a worktree")
    commands = parser.add_subparsers(dest="do", required=True, metavar="COMMAND")
    run = commands.add_parser("run", help="run a command in the box: agos box run -- npm test")
    run.add_argument("--detach", action="store_true", help="do not wait for it. For servers and apps with a window")
    run.add_argument("--root", action="store_true", help="as root of the box")
    run.add_argument("--memory", type=size, metavar="SIZE", help="the most that the box may use, such as 4G. 2G without this")
    run.add_argument("command", nargs="+", metavar="-- COMMAND")
    shot = commands.add_parser("shot", help="take a picture of the screen (1440x900) and print its path")
    shot.add_argument("file", nargs="?", help="a .png. Without it, a file that goes away with the box")
    commands.add_parser("list", help="show the boxes of all agents")
    rm = commands.add_parser("rm", help="throw the box away")
    rm.add_argument("--all", action="store_true", help="also the boxes of other agents")
    commands.add_parser("clean", help="throw away the boxes that nobody needs. A timer does this")
    for command in (run, shot, rm):  # also after the command, where agents write it
        command.add_argument("--name", default=argparse.SUPPRESS, help=argparse.SUPPRESS)
    args = parser.parse_args()

    if UID == 0:
        raise Failed("run this without sudo: a box belongs to the user of the agent")
    if args.do == "list":
        return show()
    if args.do == "clean":
        return clean()
    if args.do == "rm" and args.all:
        prepare()
        for box in boxes():
            box.remove()
        return
    box = Box.here(args.name)
    if args.do == "rm":
        prepare()
        return box.remove()
    if args.do == "run":
        box.ensure(args.memory)
        return box.run(args.command, args.root, args.detach)
    box.ensure()
    with box.in_use():
        print(box.shot(args.file))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Failed as error:
        sys.exit(f"agos box: {error}")
    except KeyboardInterrupt:
        sys.exit(130)
