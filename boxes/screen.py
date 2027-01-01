"""What an agent does with the screen of its box. Each function here is a command of "agos box" and a
tool of the MCP server, with the same name, arguments and help.

The hard cases of mouse and keyboard are from T3OS (https://github.com/pingdotgg/t3os), see LICENSE.t3os.
"""

import contextlib
import ctypes
import fcntl
import functools
import os
import re
import subprocess
import time

BUTTONS = {"left": "1", "middle": "2", "right": "3"}
WHEEL = {"up": "4", "down": "5", "left": "6", "right": "7"}
ACTIONS = {}


class Failed(Exception):
    """A message for the agent, without a stack trace."""


def action(function):
    # "open_" and "type_", because Python has its own open and type.
    ACTIONS[function.__name__.rstrip("_")] = function
    return function


def step(function):
    """An action that a recording shows. "say" is its subtitle, and the function never sees it."""
    @action
    @functools.wraps(function)
    def recorded(box, say="", **args):
        if not os.path.exists(f"{box.dir}/record"):
            return function(box, **args)
        import record
        return record.step(box, function, args, say)
    return recorded


def parameters(function):
    """The names of the arguments of an action, the types, and the defaults of those that have one."""
    real = getattr(function, "__wrapped__", function)
    names = real.__code__.co_varnames[1:real.__code__.co_argcount]
    defaults = dict(zip(reversed(names), reversed(real.__defaults__ or ())))
    return names, real.__annotations__, defaults, real is not function


def x11(box, program, *args, timeout=30):
    """Runs a program of the machine on the screen of the box, through its socket. "podman exec" would
    need 0.25 s more."""
    done = subprocess.run([f"@tools@/{program}", *args], env={**os.environ, "DISPLAY": box.screen},
                          capture_output=True, text=True, errors="replace", timeout=timeout)
    # xdotool also ends with 0 when it does not know a key.
    if done.returncode != 0 or "No such key name" in done.stderr:
        raise Failed(done.stderr.strip() or f"{program} failed")
    return done.stdout


class only_one:
    """A click in the middle of a text would send the rest of it to another window."""

    def __init__(self, box, name="input"):
        self.path = f"{box.dir}/{name}"

    def __enter__(self):
        self.file = open(self.path, "a")
        fcntl.flock(self.file, fcntl.LOCK_EX)

    def __exit__(self, *_):
        self.file.close()


@contextlib.contextmanager
def connected(box):
    """The X library, a connection to the screen, and its root window."""
    x = ctypes.CDLL("@libx11@/libX11.so.6")
    x.XOpenDisplay.restype = ctypes.c_void_p
    x.XDefaultRootWindow.restype = ctypes.c_ulong
    screen = ctypes.c_void_p(x.XOpenDisplay(box.screen.encode()))
    if not screen:
        raise Failed("the screen is gone")
    try:
        yield x, screen, ctypes.c_ulong(x.XDefaultRootWindow(screen))
    finally:
        x.XCloseDisplay(screen)


def wait_for_release(box, button):
    """Openbox takes each click first, to give the window the focus. Until it is done, X shows the
    button as pressed, and an app can already get the keys that come next."""
    with connected(box) as (x, screen, root):
        windows, places = [ctypes.c_ulong(), ctypes.c_ulong()], [ctypes.c_int() for _ in range(4)]
        mask, end = ctypes.c_uint(), time.monotonic() + 15
        while x.XQueryPointer(screen, root, *map(ctypes.byref, (*windows, *places, mask))):
            if not mask.value & (1 << (7 + int(button))):
                return
            if time.monotonic() > end:
                raise Failed("the click did not arrive in 15 s. Take a picture before you type")
            time.sleep(0.01)


def mouse(box, x, y, *args, button=None):
    if x < 0 or y < 0:
        raise Failed("a place on the screen has no negative number")
    with only_one(box):
        x11(box, "xdotool", "mousemove", str(x), str(y), *args)
        if button:
            wait_for_release(box, button)


def one_of(names, name):
    if name not in names:
        raise Failed(f"{name!r} is none of: {', '.join(names)}")
    return names[name]


@step
def click(box, x: int, y: int, button: str = "left", count: int = 1):
    """Click at a place of the picture. button: left, middle or right. count: 2 for a double click."""
    number = one_of(BUTTONS, button)
    mouse(box, x, y, "click", "--repeat", str(count), number, button=number)


@step
def move(box, x: int, y: int):
    """Move the mouse without a click, for menus that open under it."""
    mouse(box, x, y)


@step
def drag(box, x1: int, y1: int, x2: int, y2: int):
    """Drag with the left button from (x1, y1) to (x2, y2)."""
    if x2 < 0 or y2 < 0:
        raise Failed("a place on the screen has no negative number")
    # Openbox starts at the first motion and moves at the second. A drop on a page needs three over
    # the target.
    end = [arg for x in (abs(x2 - 2), abs(x2 - 1), x2) for arg in ("mousemove", str(x), str(y2), "sleep", "0.02")]
    mouse(box, x1, y1, "mousedown", "1", "sleep", "0.02",
          "mousemove", str((x1 + x2) // 2), str((y1 + y2) // 2), "sleep", "0.02", *end, "mouseup", "1", button="1")


@step
def scroll(box, x: int, y: int, direction: str = "down", amount: int = 3):
    """Turn the wheel at a place. direction: up, down, left or right. amount: steps of the wheel."""
    mouse(box, x, y, "click", "--repeat", str(amount), one_of(WHEEL, direction))


@step
def type_(box, text: str):
    """Type a text into the window that has the focus. A line break presses Return."""
    # xdotool types "\n" as Linefeed, which GTK ignores.
    text = text.replace("\r\n", "\n").replace("\n", "\r")
    with only_one(box):
        if text.isascii():
            return keys_of(box, text)
        # xdotool puts a character without a key on a spare key, and takes it away right after. An app
        # that reads the key later loses it. So put them there first, and wait before the cleanup.
        spare = re.findall(r"^keycode +(\d+) =\s*$", x11(box, "xmodmap", "-pke"), re.M)
        used = 0
        while text:
            special = list(dict.fromkeys(c for c in text if c > "\x7f"))
            end = text.index(special[len(spare)]) if len(special) > len(spare) else len(text)
            used = max(used, min(len(special), len(spare)))
            set_keys(box, spare, [f"U{ord(c):04X}" for c in special[:len(spare)]])
            time.sleep(0.2)
            keys_of(box, text[:end])
            time.sleep(0.2)
            text = text[end:]
        set_keys(box, spare, [""] * used)


def keys_of(box, text):
    if text:
        x11(box, "xdotool", "type", "--delay", "12", "--", text, timeout=30 + len(text) / 20)


def set_keys(box, codes, names):
    x11(box, "xmodmap", *(arg for code, name in zip(codes, names) for arg in ("-e", f"keycode {code} = {name}")))


@step
def key(box, keys: str):
    """Press keys, such as "Return", "ctrl+l" or "alt+Tab". Several in a row: "ctrl+a BackSpace"."""
    with only_one(box):
        x11(box, "xdotool", "key", "--", *keys.split())


@action
def windows(box):
    """List the windows on the screen: x, y, width, height and title of each."""
    rows = []
    listed = x11(box, "xprop", "-root", "_NET_CLIENT_LIST")
    for window in re.findall(r"0x[0-9a-f]+", listed.partition("#")[2]):
        try:
            place = x11(box, "xwininfo", "-id", window)
            title = x11(box, "xdotool", "getwindowname", window)
        except Failed:  # it closed just now
            continue
        numbers = re.findall(r"^  (?:Absolute upper-left [XY]|Width|Height): +(-?\d+)$", place, re.M)
        rows.append(f"{' '.join(numbers)} {' '.join(title.split())}")
    return "\n".join(rows) or "no windows"


@step
def open_(box, url: str):
    """Open a page in Chromium. The browser and its profile are only in this box."""
    return box.launch(["chromium", url])


@step
def look(box, x: int, y: int, width: int, height: int):
    """While recording: show the viewer of the video this area of the picture, with a frame around it."""
    raise Failed("nothing records now. First: record start")


@action
def record_(box, do: str, text: str = ""):
    """Make a video of your steps, for a person who reviews them. do: start (text: a title), say (text: a
    subtitle for a step without the mouse), or stop (text: the .mp4 to write). In between, use the other tools,
    and give each a short "say": what happens there, and why. A new message on the screen shows by itself."""
    import record
    return record.record(box, do, text)
