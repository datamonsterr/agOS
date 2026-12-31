"""The same walk runs during the plan and on the frozen file systems in the installer."""

from fnmatch import fnmatchcase
import os
from pathlib import Path
import stat

SIGNATURE = b"Signature: 8a477f597d28d172789f06886806bc55"


def load_rules(text=None):
    if text is None:
        text = Path(__file__).resolve().parents[1].joinpath("files.tsv").read_text()
    return [tuple(line.split("\t")) for line in text.splitlines() if line and not line.startswith("#")]


def cached(directory):
    # A symlink, a FIFO and a file with just the right name are not cache tags.
    try:
        fd = os.open(directory / "CACHEDIR.TAG", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return False
    except OSError:
        if (directory / "CACHEDIR.TAG").is_symlink():
            return False
        raise
    try:
        return stat.S_ISREG(os.fstat(fd).st_mode) and os.read(fd, len(SIGNATURE)) == SIGNATURE
    finally:
        os.close(fd)


def inventory(home, rules, skip=()):
    """Yield (action, relative path, size). A checkout always wins, including ignored and untracked files."""
    direct = {p: a for a, p, _ in rules if "*" not in p}
    anywhere = {p[3:]: a for a, p, _ in rules if p.startswith("**/")}
    patterns = [(p, a) for a, p, _ in rules if "*" in p and not p.startswith("**/")]

    def visit(path, rel, inherited, repo):
        entries = sorted(os.scandir(path), key=lambda e: e.name)
        names = {e.name for e in entries}
        repo = repo or ".git" in names or {"HEAD", "objects", "refs"} <= names
        if repo and inherited in ("replace", "cache"):
            inherited = "home"
        if not repo and "CACHEDIR.TAG" in names and cached(path) and "CACHEDIR.TAG" in anywhere:
            inherited = anywhere["CACHEDIR.TAG"]
        if rel:
            yield inherited, rel, 0
        for entry in entries:
            name = entry.name
            child = f"{rel}/{name}" if rel else name
            if child in skip:
                continue
            mode = direct.get(child) or anywhere.get(name) or inherited
            for pattern, choice in patterns:
                if fnmatchcase(child, pattern) and child.count("/") == pattern.count("/"):
                    mode = choice
            if mode in ("replace", "cache") and (repo or name == ".env" or name.startswith(".env.")):
                mode = "home"
            info = entry.stat(follow_symlinks=False)
            if stat.S_ISDIR(info.st_mode):
                yield from visit(Path(entry.path), child, mode, repo)
            elif stat.S_ISSOCK(info.st_mode):
                yield "socket", child, 0
            else:
                yield mode, child, info.st_size

    yield from visit(Path(home), "", "home", False)
