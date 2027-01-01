"""Which parts of dev/tests/remote.py passed. Each machine writes a file of its own, so the parts can run on several:
copy their files .agos/remote/parts-* into one folder. Parts count together only for the same code and image, and
one failure is a failure, also when the part passes later."""

import socket


def note(folder, code, image, name, ok):
    with (folder / f"parts-{socket.gethostname()}").open("a") as file:
        file.write(f"{'ok' if ok else 'FAIL'} {code} {image} {name}\n")


def passed(folder, code, image):
    result = {"ok": set(), "FAIL": set()}
    for file in folder.glob("parts-*"):
        for line in file.read_text().splitlines(keepends=True):
            match line.split():
                case [status, line_code, line_image, name] if (line_code, line_image) == (code, image) and line.endswith("\n"):
                    result[status].add(name)
    return result["ok"] - result["FAIL"]
