"""How much each choice downloads. What is on the stick is copied from it. The rest is counted from the
descriptions of the package cache, before anything is chosen."""

import concurrent.futures
import json
import os
import threading
import time
import urllib.request

STORE = "/nix/store"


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


class Sizes:
    def __init__(self, bundle, base):
        self.base = base
        self.items = {item["id"]: item for group in bundle for item in group["items"]}
        self.sizes = {}  # bytes to download, by the name in the store
        self.needs = {}  # what each choice downloads
        self.ready = False
        threading.Thread(target=self.count, daemon=True).start()

    def known(self):
        return {"ready": self.ready, "sizes": self.sizes if self.ready else {}, "needs": self.needs if self.ready else {}}

    def fetch(self, name):
        with urllib.request.urlopen(f"https://cache.nixos.org/{name[:32]}.narinfo", timeout=15) as answer:
            return read_narinfo(answer.read().decode())

    def maker(self, name):
        """A program that comes from its maker, such as Claude Code. Its recipe has the address."""
        with open(os.path.realpath(f"{self.base}/agos/downloads/{name}")) as file:
            url = file.read().split('("url","', 1)[1].split('"', 1)[0]
        with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=15) as answer:
            return int(answer.headers.get("Content-Length", 0)), []

    def look(self, name):
        return self.maker(name) if os.path.lexists(f"{self.base}/agos/downloads/{name}") else self.fetch(name)

    def walk(self, pool, roots, found):
        """All that these paths need and that is not here."""
        seen, todo = set(), set(roots)
        while todo:
            new = {n for n in todo if not os.path.exists(f"{STORE}/{n}")} - seen
            seen |= new
            for name, answer in zip(new, pool.map(lambda n: found.get(n) or self.look(n), new), strict=True):
                found[name] = answer
            todo = {r for name in new for r in found[name][1]}
        return sorted(seen)

    def count(self):
        """Tries again until there is a network."""
        while True:
            try:
                with open(f"{self.base}/agos/packages") as index:
                    paths = paths_of(index, {p for item in self.items.values() for p in item["packages"]})
                found, needs = {}, {}
                with concurrent.futures.ThreadPoolExecutor(24) as pool:
                    for key, item in self.items.items():
                        roots = [os.path.basename(p) for name in item["packages"] for p in paths.get(name, [])]
                        needs[key] = self.walk(pool, roots, found)
                self.sizes, self.needs = {n: size for n, (size, _) in found.items()}, needs
                self.ready = True
                return
            except (OSError, ValueError, IndexError) as error:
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
