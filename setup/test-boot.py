#!/usr/bin/env python3
"""A power cut during an update must leave a machine that starts. This runs the two programs that write the
boot menu, with folders of its own, and kills them before each change they make in /boot. After each stop, what
the menu starts must be whole. Needs strace, cc and Perl with the modules that GRUB's program needs."""

import collections
import concurrent.futures
import fnmatch
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

REPO = pathlib.Path(__file__).resolve().parent.parent
LOADER = REPO / "core/nixos/modules/system/boot/loader"
SIZE = 100_000
CHANGES = "rename,renameat,renameat2,unlink,unlinkat"


class Machine:
    """Its folders are in `root`. A copy for each stop has the same path, so it goes back there in between."""

    def __init__(self, root, kind):
        self.root, self.kind = root, kind
        self.boot, self.store = root / "boot", root / "nix/store"
        self.profiles, self.profile = root / "nix/var/nix/profiles", root / "nix/var/nix/profiles/system"
        self.env = os.environ | {"HOME": str(root)}
        for folder in (self.boot, self.store, self.profiles, root / "run", root / "bin"):
            folder.mkdir(parents=True)
        self.program("true", "exit 0")
        self.program("bootctl", r"""read -r -d '' _ || true; printf '{"parameters":{}}\0'""")
        self.program(
            "nix-env",
            f"""for link in {self.profiles}/system-*-link; do n=${{link%-link}}; echo "${{n##*-}} 2027"; done | sort -n""",
        )
        self.start_profile = self.adapt(REPO / "nix/start-profile.sh", {})
        if kind == "uefi":
            values = {
                "efiSysMountPoint": self.boot,
                "bootMountPoint": self.boot,
                "nixosDir": "/EFI/nixos",
                "timeout": 1,
                "editor": 0,
                "consoleMode": "keep",
                "distroName": "agOS",
                "nix": root,
                "systemd": root,
                "configurationLimit": 20,
                "rebootForBitlocker": "",
                "canTouchEfiVariables": 0,
                "graceful": "",
                "copyExtraFiles": root / "bin/true",
                "checkMountpoints": root / "bin/true",
                "storeDir": "/nix/store",
                "bootCountingTries": 3,
                "bootCounting": True,
                "python3": "/usr",
            }
            self.writer = [sys.executable, "-B", self.adapt(LOADER / "systemd-boot/systemd-boot-builder.py", values)]
            (self.boot / "loader").mkdir()
        else:
            program = self.adapt(LOADER / "grub/install-grub.pl", {"distroName": "agOS", "utillinux": "", "btrfsprogs": ""})
            self.writer = ["perl", program, self.grub_settings()]

    def program(self, name, text):
        path = self.root / "bin" / name
        path.write_text(f"#!{shutil.which('bash')}\n{text}\n")
        path.chmod(0o755)

    def adapt(self, source, values):
        text = source.read_text()
        for name, value in values.items():
            text = text.replace(f"@{name}@", str(value))
        for path in ("/nix/store", "/nix/var/nix/profiles", "/run/booted-system"):
            text = text.replace(path, f"{self.root}{path}")
        text = re.sub(r"(?<=[ >])/boot\b", str(self.boot), text) if source.suffix == ".sh" else text
        target = self.root / source.name
        target.write_text("set -euo pipefail\n" + text if source.suffix == ".sh" else text)
        return target

    def grub_settings(self):
        names = set(re.findall(r'get(?:List)?\("(\w+)"\)', (LOADER / "grub/install-grub.pl").read_text()))
        values = dict.fromkeys(names, "") | {
            "bootPath": self.boot,
            "storePath": self.store,
            "path": os.environ["PATH"],
            "grub": self.root,
            "copyKernels": "true",
            "fsIdentifier": "provided",
            "configurationLimit": 20,
            "timeout": 1,
            "default": 0,
        }
        attrs = "".join(f'<attr name="{n}"><string value="{v}"/></attr>' for n, v in values.items() if n != "devices")
        path = self.root / "grub.xml"
        path.write_text(f'<expr><attrs>{attrs}<attr name="devices"><list><string value="nodev"/></list></attr></attrs></expr>')
        return path

    def system(self, name):
        path = self.store / f"{name * 8}-{name}"
        if not path.exists():
            path.mkdir()
            for file in ("kernel", "initrd"):
                (self.store / f"{name * 8}-{file}").write_text(f"{file} {name} ".ljust(SIZE, name))
                (path / file).symlink_to(self.store / f"{name * 8}-{file}")
            (path / "init").touch()
            (path / "kernel-params").write_text("quiet")
            (path / "nixos-version").write_text("1")
            spec = {"init": f"{path}/init", "initrd": f"{path}/initrd", "kernel": f"{path}/kernel"}
            spec |= {"kernelParams": ["quiet"], "label": name, "system": "x86_64-linux", "toplevel": str(path)}
            (path / "boot.json").write_text(json.dumps({"org.nixos.bootspec.v1": spec, "org.nixos.specialisation.v1": {}}))
        return path

    def set_profile(self, name):
        numbers = [int(p.name.split("-")[1]) for p in self.profiles.glob("system-*-link")]
        if self.profile.exists() and self.profile.resolve() == self.system(name):
            return
        link = self.profiles / f"system-{max(numbers, default=0) + 1}-link"
        link.symlink_to(self.system(name))
        self.profile.unlink(missing_ok=True)
        self.profile.symlink_to(link.name)

    def booted(self, name):
        (self.root / "run/booted-system").unlink(missing_ok=True)
        (self.root / "run/booted-system").symlink_to(self.system(name))
        # systemd-bless-boot
        for entry in self.boot.glob("loader/entries/*+3.conf"):
            entry.rename(str(entry).replace("+3", ""))

    def steps(self, name):
        """As "keep" in nix/agos/activate.sh."""
        write = [*self.writer, self.system(name)]
        return [write, None, write, None]

    def run(self, step, name, *tracer, env={}):
        if step is None:
            menu = [self.boot / "grub/grub.cfg"] if self.kind == "bios" else sorted(self.boot.glob("loader/entries/nixos-*.conf"))
            step = ["bash", self.start_profile, self.system(name), *menu]
        done = subprocess.run([*tracer, *step], env=self.env | env, capture_output=True, text=True)
        return done.returncode, done.stdout + done.stderr

    def update(self, name, first=0, env={}):
        for number, step in list(enumerate(self.steps(name)))[first:]:
            if number == 2:
                self.set_profile(name)
            status, out = self.run(step, name, env=env)
            if status:
                return out
        return ""

    def entries(self):
        """What the menu would start, first the one it starts alone. Each: init and the files."""
        if self.kind == "bios":
            text = (self.boot / "grub/grub.cfg").read_text()
            found = re.findall(r"^\s*linux \S*(/kernels/\S+) init=(\S+).*\n\s*initrd \S*(/kernels/\S+)", text, re.M)
            return [(init, kernel, initrd) for kernel, init, initrd in found]
        conf = self.boot / "loader/loader.conf"
        wanted = re.findall(r"^(?:preferred|default) (\S+)", conf.read_text() if conf.exists() else "", re.M)
        found = []
        for path in self.boot.glob("loader/entries/*.conf"):
            fields = dict(line.split(" ", 1) for line in path.read_text().splitlines())
            name = re.sub(r"\+\d+(-\d+)?", "", path.name)
            order = ([fnmatch.fnmatch(name, w) for w in wanted], int(fields["version"]))
            init = re.search(r"init=(\S+)", fields["options"])[1]
            found.append((order, (init, fields["linux"], fields["initrd"])))
        return [entry for _, entry in sorted(found, reverse=True)]

    def starts(self, entry):
        """The name of the system, or nothing when a part is missing or from another system."""
        init, *files = entry
        system = pathlib.Path(init).parent.resolve()
        for name, file in zip(("kernel", "initrd"), files):
            file = self.boot / file.lstrip("/")
            if not (system / name).exists() or not file.exists() or file.read_bytes() != (system / name).read_bytes():
                return None
        return system.name.split("-")[1]


def unsafe_order(trace, boot):
    """What a power cut could undo or halve, because it was not on the disk before the next step needed it."""
    problems, renamed, written = [], False, set()
    for line in trace.read_text().splitlines():
        call = re.match(r"\d+\s+(\w+)\((.*)\)\s+= (-?\d+)", line)
        if not call or call[3].startswith("-"):
            continue
        name, paths = call[1], re.findall(r'"([^"]*)"', call[2])
        if name == "syncfs":
            renamed, written = False, set()
        elif name in ("fsync", "fdatasync"):
            written -= set(re.findall(r"<([^>]*)>", call[2]))
        elif not paths or not paths[-1].startswith(str(boot)):
            continue
        elif name == "openat" and re.search(r"O_WRONLY|O_RDWR", call[2]):
            written.add(paths[0])
        elif name.startswith("rename"):
            if paths[-1].endswith((".conf", ".cfg")) and paths[0] in written:
                problems.append(f"{paths[-1]} could be empty")
            if paths[-1].endswith(("loader.conf", ".cfg")) and renamed:
                problems.append(f"{paths[-1]} is there before the files it needs")
            renamed = True
        elif name.startswith("unlink") and ".tmp" not in paths[-1] and renamed:
            problems.append(f"{paths[-1]} goes before the new files are on the disk")
    return problems


def scenario(kind, name, old, space, library):
    """Updates a machine that has the systems `old` to "z", and stops it everywhere. `space` counts systems."""
    problems = []
    # In memory: these programs wait for the disk many times.
    with tempfile.TemporaryDirectory(dir="/dev/shm") as folder:
        root = pathlib.Path(folder).resolve() / "m"
        machine = Machine(root, kind)
        machine.set_profile(old[0])  # as the installer does
        for system in old:
            out = machine.update(system)
            assert not out, out
        machine.booted(old[-1])
        machine.system("z")
        kernels = machine.boot / ("EFI/nixos" if kind == "uefi" else "kernels")
        env = {}
        if space:
            (kernels / "junk.efi").write_text("x" * SIZE)
            env = {"LD_PRELOAD": str(library), "FULL_DIR": str(machine.boot), "FULL_BYTES": str(int(space * 2 * SIZE))}
        fits = space is None or space > 2
        stops = 0

        def look(when):
            entries = machine.entries()
            if not entries or not machine.starts(entries[0]):
                problems.append(f"{when}: the machine does not start. The menu has {len(entries)} entries")
            names = [machine.starts(e) for e in entries]
            if old[-1] not in names:
                problems.append(f"{when}: the menu has no {old[-1]}, which runs. It has {names}")
            return names

        before = pathlib.Path(folder) / "before"
        trace = pathlib.Path(folder) / "trace"

        def back():
            shutil.rmtree(root)
            shutil.copytree(before, root, symlinks=True)

        for number, step in enumerate(machine.steps("z")):
            if number == 2:
                machine.set_profile("z")
                look("a new profile")
            shutil.copytree(root, before, symlinks=True)
            what = f"step {number + 1}"
            status, out = machine.run(
                step, "z", "strace", "-f", "-y", "-o", trace, "-e", f"trace={CHANGES},openat,fsync,fdatasync,syncfs", env=env
            )
            if status and fits:
                problems.append(f"{what} fails: {out[-400:]}")
            problems += [f"{what}: {p}" for p in unsafe_order(trace, machine.boot)]
            for stop in range(1, 100):
                back()
                machine.run(step, "z", "strace", "-f", "-o", trace, "-e", f"trace={CHANGES}",
                            "-e", f"inject={CHANGES}:signal=KILL:when={stop}", env=env)  # fmt: skip
                if "killed by SIGKILL" not in trace.read_text():
                    break
                stops += 1
                look(f"{what}, stop {stop}")
                if fits and (out := machine.update("z", 2 * (number // 2), env)):
                    problems.append(f"{what}, stop {stop}: the next try fails: {out[-400:]}")
                if fits and look(f"the try after {what}, stop {stop}")[0] != "z":
                    problems.append(f"the try after {what}, stop {stop}: the new system does not start")
            shutil.rmtree(before)
            names = look(what)
            if status:
                break
        if fits:
            if names[0] != "z":
                problems.append(f"at the end it starts {names[0]}, and not the new system")
            if space is None and set(names) != {*old, "z"}:
                problems.append(f"at the end the menu has {names}")
            if any(p.name.endswith((".tmp", "junk.efi")) for p in kernels.iterdir()):
                problems.append(f"files that nothing needs: {sorted(p.name for p in kernels.iterdir())}")
        elif not status:
            problems.append("an update without space says that all is well")
        if stops < 3:
            problems.append(f"only {stops} stops: this tested nothing")
    return f"{kind}, {name} ({stops} stops)", problems


def main():
    with tempfile.TemporaryDirectory() as folder:
        library = pathlib.Path(folder) / "full.so"
        subprocess.run(["cc", "-shared", "-fPIC", "-o", library, REPO / "setup/full.c", "-ldl"], check=True)
        cases = [
            ("one system", "a", None),
            ("three systems", "abc", None),
            ("a full partition", "abc", 3.3),
            ("no space at all", "abc", 1.6),
        ]
        with concurrent.futures.ThreadPoolExecutor() as pool:
            jobs = [pool.submit(scenario, kind, *case, library) for kind in ("uefi", "bios") for case in cases]
            failed = False
            for job in jobs:
                name, problems = job.result()
                print("FAIL" if problems else "ok  ", name)
                for problem, times in list(collections.Counter(problems).items())[:12]:
                    print(f"       {problem}" + (f" ({times} times)" if times > 1 else ""))
                failed |= bool(problems)
    sys.exit(failed)


main()
