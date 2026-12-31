"""One disposable QEMU guest at a time. No argument or environment setting selects an SSH target."""

from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
COMMAND = ROOT / "installer/remote"


def report(names, results):
    for criterion, name in names.items():
        print("ok  " if criterion in results else "FAIL", criterion, name, flush=True)


def main(tools):
    names = {"S10.5": "start once, return on failure and install after SSH stops",
             "S10.6": "keep identity and unpushed files within 15 minutes plus the copy"}
    passed = set()
    try:
        assert COMMAND.is_file(), "missing installer/remote"
        for firmware in ("bios", "uefi"):
            exercise(tools, firmware)
        passed.update(names)
    finally:
        report(names, passed)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
