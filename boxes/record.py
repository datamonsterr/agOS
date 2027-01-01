"""Records the steps of an agent: single pictures, and one line of JSON for each step. video.py makes a video
of them. There is no recorder that runs, so the time between two steps costs nothing."""

import contextlib
import ctypes
import hashlib
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import time
import zlib

from screen import Failed, connected, only_one

WIDTH, HEIGHT = 1440, 900


class Image(ctypes.Structure):
    """The start of XImage in Xlib.h."""
    _fields_ = [("width", ctypes.c_int), ("height", ctypes.c_int), ("offset", ctypes.c_int), ("format", ctypes.c_int),
                ("data", ctypes.c_void_p)]


@contextlib.contextmanager
def camera(box):
    """A function that takes a picture in some milliseconds: 4 bytes for each pixel, blue first."""
    with connected(box) as (x, screen, root):
        x.XGetImage.restype = ctypes.POINTER(Image)

        def take():
            image = x.XGetImage(screen, root, 0, 0, WIDTH, HEIGHT, ctypes.c_ulong(0xFFFFFFFF), 2)
            if not image:
                raise Failed("no picture of the screen")
            data = ctypes.string_at(image.contents.data, WIDTH * HEIGHT * 4)
            x.XFree(ctypes.c_void_p(image.contents.data))
            x.XFree(image)
            return data
        yield take


def until_still(take, last):
    """The pictures after an action at which the screen stood still, and the one at the end."""
    kept, moving = [], False
    changed = time.monotonic()
    end = changed + 1.5
    while time.monotonic() < min(end, changed + 0.35):
        time.sleep(0.05)
        new = take()
        if new != last:
            last, moving, changed = new, True, time.monotonic()
        elif moving and time.monotonic() > changed + 0.12:
            kept.append(last)
            moving = False
    return kept + [last] if moving else kept


def keep(folder, picture):
    """The same picture twice is one file."""
    name = hashlib.blake2b(picture, digest_size=8).hexdigest()
    if not os.path.exists(f"{folder}/{name}"):
        with open(f"{folder}/{name}", "wb") as file:
            file.write(zlib.compress(picture, 1))
    return name


def write(folder, **line):
    with open(f"{folder}/steps", "a") as file:
        file.write(json.dumps(line) + "\n")


# The keys that write nothing, without their _L and _R. All others, also those that we do not know, can be a
# part of a password.
SILENT = re.compile("(ctrl|control|alt|shift|super|meta|return|enter|kp_enter|tab|backspace|escape|delete|insert|home|end|"
                    "left|right|up|down|prior|next|page_up|page_down|menu|print|pause|f[0-9]+)(_[lr])?", re.IGNORECASE)
SHORTCUT = re.compile("(ctrl|control|alt|super|meta)(_[lr])?", re.IGNORECASE)


def without_text(keys):
    """Four or more keys in a row that write a character become dots, always four."""
    def writes(press):
        *held, last = press.split("+")
        return not SILENT.fullmatch(last) and not any(map(SHORTCUT.fullmatch, held))

    shown = []
    for text, presses in itertools.groupby(keys.split(), writes):
        presses = list(presses)
        shown += ["••••"] if text and len(presses) >= 4 else presses
    return " ".join(shown)


def subtitle(do, args):
    """For a step without words. It never shows a text that was typed: that can be a password."""
    if do == "click":
        button = "" if args.get("button", "left") == "left" else f" with the {args['button']} button"
        return ("Double click" if args.get("count", 1) == 2 else "Click") + button
    if do == "key":
        return f"Press {args['keys']}"
    if do == "open":
        # Behind the "?" and before the "@" can be a key.
        start, _, rest = args["url"].partition("://")
        return f"Open {start}{'://' if rest else ''}{rest.split('?')[0].split('#')[0].rpartition('@')[2]}"
    return {"move": "Point at it", "drag": "Drag", "scroll": f"Scroll {args.get('direction', 'down')}",
            "type": "Type a text", "look": "Look here"}[do]


def step(box, function, args, say):
    """Does an action, and records it. A failed one is no step."""
    do, folder = function.__name__.rstrip("_"), f"{box.dir}/record"
    # Not the lock of the mouse: the action itself takes that one.
    with only_one(box, "recording"):
        if not os.path.exists(folder):  # it ended while we waited
            return function(box, **args)
        with camera(box) as take:
            before = take()
            if do == "look":
                x, y, width, height = (args[name] for name in ("x", "y", "width", "height"))
                if min(x, y) < 0 or min(width, height) < 1 or x + width > WIDTH or y + height > HEIGHT:
                    raise Failed(f"this area is not on the screen, which has {WIDTH}x{HEIGHT} pixels")
                result, after = None, []
            else:
                result = function(box, **args)
                after = until_still(take, before)
        if do == "key":
            args = {**args, "keys": without_text(args["keys"])}
        kept = {name: value for name, value in args.items() if name not in ("text", "url")}
        write(folder, do=do, say=say.strip() or subtitle(do, args), **kept, before=keep(folder, before),
              after=[keep(folder, each) for each in after])
    return result


def shot(box):
    """The agent looks at the screen, so the viewer should see that too."""
    folder = f"{box.dir}/record"
    with only_one(box, "recording"), camera(box) as take:
        if os.path.exists(folder):
            write(folder, do="shot", before=keep(folder, take()))


def record(box, do, text):
    folder = f"{box.dir}/record"
    if do not in ("start", "say", "stop"):
        raise Failed(f"{do!r} is none of: start, say, stop")
    with only_one(box, "recording"):
        if do == "start":
            if os.path.exists(folder):
                raise Failed("a recording runs already. First end it: record stop")
            os.mkdir(folder)
            return write(folder, title=text.strip())
        if not os.path.exists(folder):
            raise Failed("nothing records now. First: record start")
        if do == "say":
            if not text.strip():
                raise Failed("say what? Give the subtitle as the text")
            with camera(box) as take:
                return write(folder, do="say", say=text.strip(), before=keep(folder, take()))
        return stop(box, folder, text)


def stop(box, folder, path):
    path = os.path.abspath(path or f"{box.dir}/record.mp4")
    if not path.endswith(".mp4"):
        raise Failed(f"the video is an .mp4, and {path} is not. The recording goes on")
    if not os.path.isdir(os.path.dirname(path)):
        raise Failed(f"there is no folder {os.path.dirname(path)}. Make it, and stop again. The recording goes on")
    with open(f"{folder}/steps") as file:
        if not any('"say"' in line for line in file):
            shutil.rmtree(folder)
            raise Failed("there was no step, so there is no video. Start again, and then click, type or say something")
    with contextlib.suppress(Failed), camera(box) as take:  # what came after the last step
        write(folder, do="shot", before=keep(folder, take()))
    # A process of its own: it gives its memory back, and can be nice to the other agents.
    done = subprocess.run(["@coreutils@/nice", sys.executable, "-ESs", f"{os.path.dirname(__file__)}/video.py", folder],
                          env={**os.environ, "FONTCONFIG_FILE": "@fonts@"}, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, errors="replace")
    try:
        if done.returncode != 0:
            raise OSError("\n".join(done.stderr.strip().splitlines()[-5:]))
        shutil.move(f"{folder}/video.mp4", path)
    except OSError as error:
        raise Failed(f"no video: {error}\nThe recording is still there, so you can stop again") from None
    shutil.rmtree(folder)
    return f"{path} {done.stdout.strip()} s {os.path.getsize(path) / 1e6:.1f} MB"
