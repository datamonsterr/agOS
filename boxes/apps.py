"""Programs from nixpkgs for one box, without the 20 seconds that Nix needs to read all of nixpkgs."""

import os

from box import quiet
from screen import Failed


def add(box, package: str):
    """Install a program from nixpkgs in the box, such as gimp. "agos search" finds the names."""
    # The list that "agos apply" uses. A line has the name, the store paths and the main program.
    with open(os.path.realpath("/run/current-system/agos/packages")) as file:
        lines = "\n" + file.read()
    at = lines.find(f"\n{package}\t") + 1
    if not at or "\n" in package:
        raise Failed(f"there is no package {package}. Look for its name: agos search {package}")
    _, paths, program = lines[at:lines.index("\n", at)].split("\t")
    done = quiet(*box.exec(), "nix", "profile", "add", *paths.split())
    if done.returncode != 0:
        raise Failed(done.stderr.strip()[-2000:])
    return f"{package} is installed" + (f". Its program is {program}" if program else "")
