"""How much each choice downloads, and whether it still can. What is on the stick is copied from it. The rest
is counted from the descriptions of the package cache, before anything is chosen."""

import concurrent.futures
import http.client
import json
import os
import re
import threading
import time
import urllib.error
import urllib.request

import saved

STORE = "/nix/store"
PREBAKED = "/iso/agos-root.paths"
CACHE = "https://cache.nixos.org"


def prebaked_names():
    """Store path basenames already baked into the stick's pre-built XFS root image."""
    try:
        with open(PREBAKED, encoding="utf-8") as file:
            return {os.path.basename(line.strip()) for line in file if line.strip()}
    except OSError:
        return set()


def paths_of(index, names):
    """The store paths of packages, from the index of the base system: name, paths, program."""
    found = {}
    for line in index:
        name, _, rest = line.partition("\t")
        if name in names:
            found[name] = rest.split("\t")[0].split(" ")
    return found


def read_narinfo(text):
    fields = dict(line.split(": ", 1) for line in text.splitlines() if ": " in line)
    return int(fields.get("FileSize", 0)), fields.get("References", "").split()


class Gone(saved.Bad):
    """Another try does not help."""


def refused(status):
    """An answer that stays the same. The others say that the server has too much to do."""
    return 400 <= status < 500 and status not in (408, 425, 429)


def head(url):
    """How big this download is."""
    host = url.split("/")[2]
    try:
        with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=5) as answer:
            return int(answer.headers.get("Content-Length", 0))
    except urllib.error.HTTPError as error:
        error.close()
        if refused(error.code):
            raise Gone(f"{host} does not have it any more, or not for this network ({error.code})") from error
        raise


def again(ask, what):
    """A lookup without an answer is repeated alone, and the others do not wait for long."""
    for left in (2, 1, 0):
        try:
            return ask(what)
        except (OSError, http.client.HTTPException):
            if not left:
                raise


def servers(script):
    """What a machine downloads at its first start, from the program that does it: nix/server.sh."""
    found = {}
    for name, part in re.findall(r"^  (\w+)\)\n(.*?)^    ;;$", script, re.M | re.S):
        fields = dict(re.findall(r"\b(url|file|installer)=(\S+)", part))
        if "url" in fields:
            found[name] = [f"{fields['url']}/{fields[k]}" for k in ("file", "installer") if k in fields]
    return found


class Sizes:
    def __init__(self, bundle, base):
        self.base = base
        self.items = {item["id"]: item for group in bundle for item in group["items"]}
        self.sizes = {}  # bytes to download, by the name in the store
        self.needs = {}  # what each choice downloads
        self.gone = {}  # why a choice cannot be downloaded
        self.ready = False
        self.found = {}  # name: bytes, and what it needs. It stays when a try fails
        self.own = threading.local()
        threading.Thread(target=self.count, daemon=True).start()

    def known(self):
        if not self.ready:
            return {"ready": False, "sizes": {}, "needs": {}, "gone": {}}
        return {"ready": True, "sizes": self.sizes, "needs": self.needs, "gone": self.gone}

    def fetch(self, name):
        """Each thread keeps its connection: a poor network loses some of hundreds of new ones."""
        if not getattr(self.own, "link", None):
            kind, _, host = CACHE.partition("://")
            self.own.link = {"http": http.client.HTTPConnection, "https": http.client.HTTPSConnection}[kind](host, timeout=5)
        try:
            self.own.link.request("GET", f"/{name[:32]}.narinfo")
            answer = self.own.link.getresponse()
            text = answer.read().decode()
        except BaseException:
            self.own.link.close()
            raise
        if refused(answer.status):
            raise Gone(f"{CACHE} does not have {name[33:]} ({answer.status})")
        if answer.status != 200:
            raise OSError(f"{CACHE} says {answer.status} for {name}")
        return read_narinfo(text)

    def maker(self, name):
        """A program that comes from its maker, such as Claude Code. Its recipe has the address."""
        with open(os.path.realpath(f"{self.base}/agos/downloads/{name}")) as file:
            return head(file.read().split('("url","', 1)[1].split('"', 1)[0]), []

    def is_from_maker(self, name):
        return os.path.lexists(f"{self.base}/agos/downloads/{name}")

    def look(self, name):
        if name not in self.found:
            self.found[name] = again(self.maker if self.is_from_maker(name) else self.fetch, name)
        return self.found[name]

    def walk(self, pool, roots):
        """All that these paths need and that is not here."""
        seen, todo = set(), set(roots)
        while todo:
            new = {n for n in todo if not os.path.exists(f"{STORE}/{n}")} - seen
            seen |= new
            todo = {r for _, needs in pool.map(self.look, new) for r in needs}
        return sorted(seen)

    def look_at_all(self, ids):
        """What each of these downloads, and why it cannot."""
        with open(f"{self.base}/agos/packages") as index:
            paths = paths_of(index, {p for key in ids for p in self.items[key]["packages"]})
        with open(f"{self.base}/etc/agos/server") as script:
            later = servers(script.read())
        needs, gone = {}, {}
        with concurrent.futures.ThreadPoolExecutor(12) as pool:
            for key in ids:
                roots = [os.path.basename(p) for name in self.items[key]["packages"] for p in paths.get(name, [])]
                try:
                    needs[key] = self.walk(pool, roots)
                    list(pool.map(lambda url: again(head, url), later.get(self.items[key].get("service"), [])))
                except Gone as error:
                    needs[key], gone[key] = [], str(error)
        return needs, gone

    def all_local(self, ids):
        """True when every Nix store package for `ids` is already on the stick (live store or pre-built root image)."""
        pkg_names = {p for key in ids for p in self.items[key]["packages"]}
        if not pkg_names:
            return False
        baked = prebaked_names()
        with open(f"{self.base}/agos/packages") as index:
            paths = paths_of(index, pkg_names)
        roots = [os.path.basename(p) for name in pkg_names for p in paths.get(name, [])]
        return bool(roots) and all(n in baked or os.path.exists(f"{STORE}/{n}") for n in roots)

    def check(self, ids):
        """Right before the disk is erased, because a maker can take a program away at any time.
        Skipped when every selected package is already on the stick so offline installs finish under 60 s."""
        if self.all_local(ids):
            return
        for name in [n for n in list(self.found) if self.is_from_maker(n)]:
            self.found.pop(name, None)
        gone = self.look_at_all(ids)[1]
        self.gone = {**self.gone, **gone}
        for key, why in gone.items():
            raise Gone(f"{self.items[key]['title']} cannot be downloaded: {why}. Nothing was erased. Go on without it")

    def count(self):
        """Tries again until there is a network."""
        while True:
            try:
                needs, self.gone = self.look_at_all(list(self.items))
                self.sizes, self.needs = {n: size for n, (size, _) in list(self.found.items())}, needs
                self.ready = True
                return
            except (OSError, ValueError, IndexError, http.client.HTTPException) as error:
                print(f"The sizes of the downloads: {error}", flush=True)
                time.sleep(5)


if __name__ == "__main__":
    import sys

    with open(sys.argv[1]) as file:
        counted = Sizes(json.load(file), sys.argv[2])
    while not counted.ready:
        time.sleep(0.1)
    for key, names in counted.needs.items():
        print(f"{sum(counted.sizes[n] for n in names) / 1e6:8.0f} MB  {key}")
