"""What the stick does, from the start to the restart. The page only shows the state of this, so an install
that needs no answer also works when there is no picture."""

import collections
import datetime
import itertools
import os
import threading
import time
import traceback

import disks
import net
import saved

GIB = 1 << 30
LONGEST_LOG = 20000
OTHER_DISKS = "The disks of this computer have changed. Nothing was erased. Look at them again"


def disk_text(disk):
    return f"{disk['model']}, {disk['size']}"


class Flow:
    """`machine` is the computer: see Machine in __main__.py, and the one in the tests."""

    def __init__(self, machine, bundle, presets):
        self.machine = machine
        self.bundle = bundle
        self.presets = presets
        self.known = {item["id"] for group in bundle for item in group["items"]}
        self.titles = {item["id"]: item["title"] for group in bundle for item in group["items"]}
        self.lock = threading.RLock()
        self.joining = threading.Lock()  # one Wi-Fi at a time
        self.pause = 15  # seconds between two tries of the saved Wi-Fi
        self.changed = threading.Condition(self.lock)
        self.screen = "starting"
        # Another number when the page has to be made again, also after this program has started again.
        self.view = time.monotonic_ns() // 1_000_000
        self.problem = None  # why the saved configuration is not used
        self.answers = None  # of the stick, or of the page
        self.secrets = {}
        self.machines = []
        self.damaged = False  # the list of them, so only a person knows which name is free
        self.keys = []
        self.writable = False
        self.disks = []
        self.raid = False
        self.no_choice = {"disks": [], "removable": False}
        self.sticks = []
        self.notice = None  # why it asks again
        self.network = {"state": "waiting", "error": None}
        self.clock_corrected = False
        self.zone = "UTC"
        self.taken = set()
        self.deadline = None
        self.disk = None
        self.unattended = False
        self.steps = []
        self.percent, self.text = 0, "Starting"
        self.error = None
        self.watching = False
        self.log = collections.deque(maxlen=LONGEST_LOG)
        self.done = None
        # What is on the stick now, and whether a secret ever was.
        self.kept = {"secrets": False, "erase": False, "ever": False, "error": None, "text": ""}

    # What the page sees.

    def state(self):
        with self.lock:
            left = None if self.deadline is None else max(0, round(self.deadline - time.monotonic()))
            answers = self.answers or {}
            return {
                "screen": self.screen,
                "view": self.view,
                "problem": self.problem,
                "checks": self.checks(),
                "disks": [{**d, "name": self.name(d)} for d in self.disks],
                "raid": self.raid,
                "no_choice": self.no_choice,
                "notice": self.notice,
                "name": self.name(),
                "zone": answers.get("timezone") or self.zone,
                "bundle": self.bundle,
                "presets": self.presets,
                "chosen": answers.get("bundle"),
                "chosen_keys": answers.get("ssh_keys", []),
                "stick_keys": self.keys,
                "machines": [m["name"] for m in self.machines],
                "seconds": left,
                "disk": self.disk,
                "steps": self.steps,
                "percent": self.percent,
                "text": self.text,
                "error": self.error,
                "done": self.done,
                "kept": self.kept,
                "writable": self.writable,
                "unattended": self.unattended,
            }

    def checks(self):
        memory = self.machine.memory()
        return {
            # The graphics card can take a part of 4 GB, so a machine with 4 GB never shows all of it.
            "memory": {"gb": round(memory / GIB, 1), "state": "ok" if memory >= 3.2 * GIB else "little" if memory >= 1.8 * GIB else "bad"},
            "firmware": self.machine.firmware,
            "network": {**self.network, "addresses": self.machine.addresses() if self.network["state"] == "ok" else []},
            "clock": {"time": datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%d %H:%M"), "corrected": self.clock_corrected},
        }

    def name(self, disk=None):
        """The next free one. A machine that this stick has installed before keeps its name. Some cheap disks all
        have the same serial, so it says nothing when two machines have it, when it is on another kind of disk,
        or when the network has that name."""
        if self.damaged:
            return ""
        before = self.names_before(disk) if disk else []
        if len(before) == 1 and before[0] not in self.taken:
            return before[0]
        wanted = (self.answers or {}).get("name", "agos-1")
        return saved.next_name(wanted, {m["name"] for m in self.machines} | self.taken)

    def names_before(self, disk, same=True):
        """The machines that had this disk. With `same` False, those that had another one with its serial."""
        found = [m for m in self.machines if disk["serial"] and m.get("serial") == disk["serial"]]
        return [m["name"] for m in found if (m.get("disk") in (None, disk_text(disk))) == same]

    def warnings(self, bundle):
        """What works, and is probably not what somebody wants. For the last page before the install."""
        chosen = set(bundle)
        *first, last = [self.titles[i] for i in ("goat2", "t3code", "orca") if i in chosen] or [""]
        servers = " and ".join(filter(None, (", ".join(first), last)))
        found = []
        if servers and "git" not in chosen:
            found.append(f"{servers} cannot work on code without Git.")
        if servers and "ssh" not in chosen:
            found.append(f"Without SSH, you can use {servers} only at the machine itself.")
        if "tailscale" in chosen and "ssh" not in chosen:
            found.append("Without SSH, nobody can log in over Tailscale.")
        for one, needs in self.presets["languages"].items():
            found += [f"{self.titles[one]} cannot build programs without {self.titles[i]}." for i in needs if one in chosen and i not in chosen]
        return found

    def show(self, screen, **values):
        with self.lock:
            self.screen, self.deadline, self.notice = screen, None, None
            self.view += 1
            for key, value in values.items():
                setattr(self, key, value)
            self.changed.notify_all()
        print(f"screen {screen}", flush=True)

    def note(self, line):
        for secret in self.secret_words():
            line = line.replace(secret, "***")
        self.log.append(line)
        print(line, flush=True)

    def secret_words(self):
        wifi = self.secrets.get("wifi") or {}
        return [w for w in (wifi.get("password"), self.secrets.get("tailscale_key")) if w]

    # From the start to the first question.

    def start(self):
        print("screen starting", flush=True)
        self.guarded(self.first_look)

    def guarded(self, work, *args):
        """For what no page waits for. Without this, the page would show the same screen for ever."""
        try:
            work(*args)
        except Exception as error:
            self.note(traceback.format_exc())
            self.show("trouble", error={"text": str(error) or type(error).__name__, "saved": False})

    def say(self, text):
        """What it does before the first question."""
        with self.lock:
            if self.screen == "starting":
                self.text = text

    def first_look(self):
        self.say("Reading the configuration on this stick")
        found = self.machine.stick.load(self.known)
        with self.lock:
            self.answers, self.problem = found["answers"], found["problem"]
            # What somebody has typed since the start is newer.
            self.machines, self.secrets = found["machines"], {**found["secrets"], **self.secrets}
            self.keys, self.writable, self.damaged = found["keys"], found["writable"], found["damaged"]
            self.kept["ever"] = bool(found["secrets"])
        self.look_at_disks()
        if self.two_sticks():
            return
        if not self.watching:
            self.watching = True
            threading.Thread(target=self.watch_network, daemon=True).start()
        if self.answers and not self.damaged:
            self.go_on()
        else:
            self.show("form")

    def look_at_disks(self):
        self.say("Looking at the disks")
        found, raid, sticks, no_choice = self.machine.scan(self.say)
        with self.lock:
            self.disks, self.raid, self.sticks, self.no_choice = found, raid, sticks, no_choice

    def two_sticks(self):
        """Linux can take either of them for its own files. So nobody knows whose answers these are."""
        if len(self.sticks) < 2:
            return False
        self.show("two-sticks")
        self.machine.restart(lambda: None, lambda: False, self.sticks)
        return True

    def go_on(self, asked=None):
        """The saved configuration, on this machine. It looks at the disks again after each time that it has
        waited. `asked` is why a person must say yes, also when the rules do not want that."""
        with self.lock:
            self.unattended = True
        looked_for_names = False
        while True:
            self.look_at_disks()
            if self.two_sticks():
                return
            decided = disks.plan(self.disks, self.answers["erase_without_asking"])
            if decided.get("why") == "agos":
                self.show("agos")
                self.machine.restart(lambda: None, lambda: self.screen != "agos")
                return
            if decided.get("why") == "no-disk":
                self.show("no-disk")
                return
            if self.network["state"] != "ok":
                self.say("Waiting for the network")
                if not self.wait_for_network(20) and not self.saved_wifi():
                    self.show("network")
                    if not self.wait_on_page():
                        return
            elif not looked_for_names:
                self.look_for_names()
                looked_for_names = True
            else:
                break
        if decided["do"] == "start" and not asked and (others := self.names_before(decided["disk"], same=False)):
            asked = f"The disk has the same serial number as the one of {others[0]}, and is another disk. So this computer gets a new name"
        if decided["do"] == "ask" or asked:
            self.show("ask", notice=asked)
            return
        self.show("countdown", disk=decided["disk"])
        with self.lock:
            self.deadline = time.monotonic() + decided["seconds"]
            while self.screen == "countdown" and (left := self.deadline - time.monotonic()) > 0:
                self.changed.wait(left)
            if self.screen != "countdown":
                return
            # Another try after a failure then has the same name.
            self.answers = {**self.answers, "name": self.name(self.disk)}
            self.show("working", steps=[], percent=0, text="", error=None)
        self.install({**self.answers, "disk": self.disk["path"]}, self.disks)

    def look_for_names(self):
        self.say("Looking for machines that have this name already")
        near = itertools.islice(saved.names_like(self.answers["name"]), 12)
        before = [name for disk in self.disks for name in self.names_before(disk)]
        self.taken = self.machine.names_in_use(list(dict.fromkeys([*near, *before])))

    # Network.

    def watch_network(self):
        """Goes on for ever: a cable can come at any time."""
        guessed = False
        while True:
            # Whatever another server answers, this loop must go on.
            try:
                if self.machine.has_address():
                    right = self.machine.probe()
                    self.clock_corrected = self.machine.correct_clock(right) or self.clock_corrected
                    now = {"state": "ok", "error": None}
                else:
                    now = {"state": "none", "error": None}
            except Exception as error:
                now = {"state": "bad", "error": str(error) or type(error).__name__}
            with self.lock:
                if now != self.network:
                    self.network = now
                    self.changed.notify_all()
            if now["state"] == "ok" and not guessed:
                guessed = True
                threading.Thread(target=self.guess_zone, daemon=True).start()
            time.sleep(10 if now["state"] == "ok" else 1)

    def guess_zone(self):
        """On its own: nothing waits for this answer."""
        self.zone = self.machine.zone() or self.zone

    def wait_for_network(self, seconds):
        with self.lock:
            return self.changed.wait_for(lambda: self.network["state"] == "ok", seconds)

    def wait_on_page(self):
        """Nobody may be there, and a Wi-Fi can come back later. True with a network, False when a person has
        chosen something else."""
        while True:
            with self.lock:
                self.changed.wait_for(lambda: self.network["state"] == "ok" or self.screen != "network", self.pause)
                if self.screen != "network" or self.network["state"] == "ok":
                    return self.screen == "network"
            self.saved_wifi()

    def saved_wifi(self):
        wifi = self.secrets.get("wifi")
        if not wifi:
            return False
        try:
            with self.joining:
                if self.network["state"] != "ok":
                    self.machine.connect(wifi["ssid"], wifi.get("password", ""))
        except (net.NoNetwork, saved.Bad, KeyError) as error:
            self.note(f"The Wi-Fi of the stick: {error}")
            return False
        return self.wait_for_network(20)

    def join_wifi(self, ssid, password):
        with self.joining:
            self.machine.connect(ssid, password)
            with self.lock:
                self.secrets["wifi"] = {"ssid": ssid, "password": password}
        if not self.wait_for_network(15):
            raise net.NoNetwork(self.network["error"] or f"{ssid} has no internet")

    # Answers of a person.

    def stop(self):
        with self.lock:
            if self.screen == "countdown":
                self.show("ask")

    def change(self):
        """Back to the questions, with the answers of the stick filled in."""
        with self.lock:
            if self.screen not in ("ask", "countdown", "network", "no-disk", "agos", "failed"):
                raise saved.Bad("this cannot be changed now")
            self.show("form", unattended=False)

    def look_again(self):
        """After somebody has added a disk, or after something went wrong."""
        with self.lock:
            if self.screen == "trouble":
                self.show("starting", text="Looking at the disks")
                threading.Thread(target=self.start, daemon=True).start()
                return
        self.look_at_disks()
        if self.screen == "no-disk" and any(not d["too_small"] for d in self.disks):
            threading.Thread(target=self.guarded, args=(self.go_on,), daemon=True).start()

    def again(self):
        """A machine that has agOS is only installed again when a person says so."""
        if self.screen == "agos":
            self.look_for_names()
        with self.lock:
            if self.screen != "agos":
                raise saved.Bad("there is nothing to install again")
            self.show("ask")

    def default_bundle(self, keys):
        """Everything preinstalled by default. SSH is enabled automatically when public keys are present."""
        return [
            item["id"]
            for group in self.bundle
            for item in group["items"]
            if item.get("default") and (keys or item["id"] != "ssh")
        ]

    def begin(self, given, seen):
        """Checks the answers of the page and starts. `given` can have only a disk: defaults are filled in
        automatically from the stick (auto name, auto timezone, *.pub keys, full default bundle, auto_update)."""
        now, raid, sticks, no_choice = self.machine.scan()
        with self.lock:
            if self.screen not in ("form", "ask", "failed"):
                raise saved.Bad("an install runs already")
            again = self.screen == "failed"
            # A failed install has changed its own disk already. The page then has not shown the disks.
            same = not disks.changed(self.disks, now, self.disk["path"] if again else None)
            if not again:
                same = same and seen == [d["mark"] for d in self.disks]
            # The form starts without the leave to erase: its last page asks for that again.
            base = {} if self.screen == "form" else self.answers or {}
            erase = base.get("erase_without_asking", False)
            disk = next((d for d in now if d["path"] == given.get("disk")), None)
            name = self.name(disk)
            defaults = {}
            if self.screen == "form":
                stick_keys = [k["key"] for k in self.keys]
                effective_keys = given["ssh_keys"] if "ssh_keys" in given else stick_keys
                defaults = {
                    "timezone": self.zone,
                    "ssh_keys": effective_keys,
                    "bundle": self.default_bundle(effective_keys),
                    "auto_update": True,
                }
            answers = saved.check({"version": 1, "name": name, **defaults, **base, "erase_without_asking": erase, **given}, self.known)
            if self.screen == "ask":
                answers["name"] = name
            if disk and same:
                if answers["name"] in {m["name"] for m in self.machines} and answers["name"] != name:
                    raise saved.Bad(f"{answers['name']} is the name of another machine of this stick")
                other = next((d for d in now if d["labels"] and d is not disk), None)
                if other:
                    raise saved.Bad(disks.also_has_agos(other))
                if disk["too_small"]:
                    raise saved.Bad(f"this disk has {disk['size']}, and agOS needs 20 GB")
            if "tailscale_key" in given:
                self.secrets["tailscale_key"] = given["tailscale_key"].strip()
            self.answers, self.disks, self.raid, self.sticks, self.no_choice = answers, now, raid, sticks, no_choice
            self.damaged = False
            if not disk or not same:
                self.show("ask", notice=OTHER_DISKS)
                return
            self.show("working", disk=disk, steps=[], percent=0, text="", error=None)
        threading.Thread(target=self.guarded, args=(self.install, {**answers, "disk": disk["path"]}, now), daemon=True).start()

    # The install.

    def step(self, name):
        with self.lock:
            for old in self.steps:
                old["done"] = True
            self.steps = [*self.steps, {"name": name, "done": False}]
            self.text = ""
        self.note(f"step {name}")

    def progress(self, percent, text):
        with self.lock:
            self.percent, self.text = percent, text

    def install(self, answers, seen):
        self.log.clear()
        started = time.monotonic()
        try:
            local = self.machine.install(answers, dict(self.secrets), self.disk, self.step, self.progress, self.note, seen)
        except self.machine.other_disks as error:
            self.note(str(error))
            self.guarded(self.ask_again)
            return
        except Exception as error:  # Whatever it is, the owner must see it.
            if not isinstance(error, self.machine.expected):
                self.note(traceback.format_exc())
            self.failed(error)
            return
        minutes = (time.monotonic() - started) / 60
        self.note(f"{answers['name']} is ready after {minutes:.1f} minutes")
        self.answers = {k: v for k, v in answers.items() if k != "disk"}
        record = {
            "name": answers["name"],
            "installed": datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%d"),
            "disk": disk_text(self.disk),
            "serial": self.disk["serial"],
        }
        error = None
        try:
            self.machine.stick.installed(record)
            if not self.unattended:
                self.machine.stick.save(self.answers, None)
        except OSError as problem:
            error = str(problem)
        with self.lock:
            self.machines = [*(m for m in self.machines if m["name"] != record["name"]), record]
            for old in self.steps:
                old["done"] = True
            done = {
                "name": answers["name"],
                "addresses": self.machine.addresses(),
                "minutes": round(minutes, 1),
                "bundle": answers["bundle"],
                "has_secrets": any(self.secrets.values()),
                "tailscale_key": bool(self.secrets.get("tailscale_key")),
                "restarts": local,
            }
            self.show("done", percent=100, done=done, kept=self.on_stick(error))
            if local:
                self.deadline = time.monotonic() + 30
        self.machine.restart(lambda: None if self.deadline is None else self.deadline - time.monotonic(), lambda: False)

    def ask_again(self):
        if self.unattended:
            self.go_on(OTHER_DISKS)
        else:
            self.look_at_disks()
            self.show("ask", notice=OTHER_DISKS)

    def failed(self, error):
        self.note(f"failed: {error}")
        saved_log = True
        try:
            self.machine.stick.log("\n".join(self.log) + "\n")
        except OSError:
            saved_log = False
        line = str(error)
        for secret in self.secret_words():
            line = line.replace(secret, "***")
        self.show("failed", error={"text": line, "saved": saved_log})

    def stay(self):
        """Somebody reads the last page, so it gets more time."""
        with self.lock:
            if self.screen == "done" and self.deadline is not None:
                self.deadline = max(self.deadline, time.monotonic() + 30)

    def keep(self, secrets, erase):
        """The two choices for the other machines. Written at once: the stick can go at any moment."""
        with self.lock:
            if self.screen != "done":
                raise saved.Bad("nothing is installed yet")
            error = None
            try:
                self.machine.stick.save({**self.answers, "erase_without_asking": erase}, {k: v for k, v in self.secrets.items() if v} if secrets else None)
            except OSError as problem:
                error = str(problem)
            self.kept = self.on_stick(error)
        self.stay()

    def on_stick(self, error):
        """Read from the stick, and not what somebody wanted."""
        found = self.machine.stick.load(self.known)
        secrets = bool(found["secrets"])
        erase = bool(found["answers"] and found["answers"]["erase_without_asking"])
        return {"secrets": secrets, "erase": erase, "ever": self.kept["ever"] or secrets, "error": error, "text": self.promise(secrets, error)}

    def promise(self, secrets, error):
        """What this stick does on the next computer. Nobody reads it after an install without a person, but
        then a name that is not on the stick can come twice."""
        if self.unattended:
            return f"The stick could not remember the name {self.answers['name']}: {error}. The next computer could get the same one." if error else ""
        if error:
            return f"The stick could not save this configuration: {error}"
        rest = "With one empty disk it installs by itself, and with data on its disk it wants one key."
        if self.secrets.get("wifi") and not secrets:
            return f"Your configuration is saved on the stick now, without the Wi-Fi password. Start another computer from it: without a cable, it asks for the Wi-Fi first. {rest}"
        return f"Your configuration is saved on the stick now. Start another computer from it. {rest}"

    def restart_now(self):
        with self.lock:
            if self.screen == "working":
                raise saved.Bad("an install runs")
        os.sync()
        self.machine.reboot()
