"""Makes the video of a recording: record.py starts it with the folder. First it plans every frame, and then
it draws them with cairo and gives them to ffmpeg. A time without motion is one frame, however long it is."""

import collections
import ctypes
import functools
import json
import math
import re
import subprocess
import sys
import zlib

WIDTH, HEIGHT, BAND = 1440, 900, 100
FPS = 25
ZOOM = 1.8
TILE = 16
ALL = (0.0, 0.0, 1.0)  # a view: its left, its top, and how much bigger it shows the screen
BLUE, ORANGE = (0.16, 0.55, 1.0), (1.0, 0.55, 0.1)

# One frame of the plan. "mix" is how much of the picture "new" is visible over "old". "marks" are the
# things around the pointer: a name, a place, and how far the motion is, from 0 to 1. "badge" is what
# was pressed, "keys" or "words", its text, and how strong it is, from 0 to 1.
Frame = collections.namedtuple("Frame", "old new mix view pointer marks step ticks badge", defaults=[()])

# Ticks of a badge: it comes, is there before the effect, stays with it, and fades away. A word is read faster.
COME, BEFORE, STAY, FADE = 3, 5, {"keys": 25, "words": 15}, 10
NAMES = {"return": "Enter ⏎", "enter": "Enter ⏎", "kp_enter": "Enter ⏎", "tab": "Tab ⇥", "backspace": "Backspace", "escape": "Esc", "delete": "Del", "insert": "Ins",
         "control": "Ctrl", "prior": "Page Up", "next": "Page Down", "left": "←", "right": "→", "up": "↑", "down": "↓",
         "plus": "+", "minus": "-", "equal": "=", "slash": "/", "backslash": "\\", "period": ".", "comma": ",", "question": "?"}


class Pointer(ctypes.c_void_p):
    """A c_void_p comes back as a number, which ctypes would then cut to 32 bits."""


CAIRO = ctypes.CDLL("@cairo@/libcairo.so.2")
PANGO = ctypes.CDLL("@pango@/libpangocairo-1.0.so.0")
GLIB = ctypes.CDLL("@glib@/libgobject-2.0.so.0")
for library, name in ((CAIRO, "cairo_image_surface_create_for_data"), (CAIRO, "cairo_create"),
                      (PANGO, "pango_cairo_create_layout"), (PANGO, "pango_font_description_from_string")):
    getattr(library, name).restype = Pointer


@functools.lru_cache(4)
def picture(name):
    with open(f"{sys.argv[1]}/{name}", "rb") as file:
        return zlib.decompress(file.read())


# --- What changed between two pictures

def changes(old, new):
    """The areas that differ, as (left, top, right, bottom), and the part of the screen that differs."""
    tiles, line = {}, WIDTH * 4
    for y in range(HEIGHT):
        a, b = old[y * line:(y + 1) * line], new[y * line:(y + 1) * line]
        if a != b:
            for x in range(0, line, TILE * 4):
                if a[x:x + TILE * 4] != b[x:x + TILE * 4]:
                    place = x // (TILE * 4), y // TILE
                    tiles[place] = (tiles[place][0] if place in tiles else y, y + 1)
    part, areas = len(tiles) * TILE * TILE / (WIDTH * HEIGHT), []
    while tiles:
        place, (top, bottom) = tiles.popitem()
        left = right = place[0]
        near = [place]
        while near:
            x, y = near.pop()
            for other in [(x + i, y + j) for i in (-2, -1, 0, 1, 2) for j in (-2, -1, 0, 1, 2)]:
                if other in tiles:
                    first, last = tiles.pop(other)
                    top, bottom = min(top, first), max(bottom, last)
                    left, right = min(left, other[0]), max(right, other[0])
                    near.append(other)
        areas.append((left * TILE, top, (right + 1) * TILE, bottom))
    return areas, part


def same(area, one, other):
    left, top, right, bottom = area
    return all(one[(y * WIDTH + left) * 4:(y * WIDTH + right) * 4] == other[(y * WIDTH + left) * 4:(y * WIDTH + right) * 4]
               for y in range(top, bottom))


# --- The plan

def view_of(area, most=ZOOM):
    """The view with this area in the middle, as near as it fits, and never over the edge of the screen."""
    left, top, right, bottom = area
    zoom = max(1.0, min(most, WIDTH / max((right - left) * 1.25, 1), HEIGHT / max((bottom - top) * 1.25, 1)))
    x, y = (left + right) / 2 - WIDTH / zoom / 2, (top + bottom) / 2 - HEIGHT / zoom / 2
    return (min(max(x, 0.0), WIDTH - WIDTH / zoom), min(max(y, 0.0), HEIGHT - HEIGHT / zoom), zoom)


def visible(area, view, edge=0.0):
    x, y, zoom = view
    left, top, right, bottom = area
    space = edge * WIDTH / zoom
    return x + space <= left and right <= x + WIDTH / zoom - space and y + space <= top and bottom <= y + HEIGHT / zoom - space


def ease(t):
    return t * t * (3 - 2 * t)


class Plan:
    def __init__(self, first):
        self.frames = []
        self.picture, self.view, self.pointer, self.step = first, ALL, (WIDTH / 2, HEIGHT / 2), 0
        self.frame = ()  # an area that gets a line around it
        self.shown = collections.deque([first], 6)
        self.pressed = None  # the frame at which the step presses something

    def add(self, ticks=1, new=None, mix=0.0, marks=()):
        if self.frame:
            marks = (("frame", self.frame, 1.0), *marks)
        self.frames.append(Frame(self.picture, new or self.picture, mix, self.view, self.pointer, marks, self.step, ticks))

    def hold(self, seconds):
        # A player can only jump to a frame, so there is one in each second.
        ticks = round(seconds * FPS)
        while ticks > 0:
            self.add(min(ticks, FPS))
            ticks -= FPS

    def move(self, view=None, pointer=None, new=None, marks=lambda t: ()):
        """Moves the view and the pointer and changes the picture, all at the same time."""
        old_view, old_pointer = self.view, self.pointer
        view, pointer = view or old_view, pointer or old_pointer
        far = math.dist(old_pointer, pointer)
        seconds = max(0.16 if new else 0.0, min(0.3 + far / 2000, 0.8) if far > 2 else 0.0, 0.6 if view != old_view else 0.0)
        count = round(seconds * FPS)
        for i in range(1, count + 1):
            t = ease(i / count)
            if view != old_view:
                zoom = old_view[2] * (view[2] / old_view[2]) ** t
                # The place moves with the zoom, or the way would be a curve.
                part = t if view[2] == old_view[2] else (1 / old_view[2] - 1 / zoom) / (1 / old_view[2] - 1 / view[2])
                self.view = (*(a + (b - a) * part for a, b in zip(old_view[:2], view[:2])), zoom)
            # A hand does not draw a straight line.
            bend = math.sin(math.pi * t) * 0.06
            (x1, y1), (x2, y2) = old_pointer, pointer
            self.pointer = (x1 + (x2 - x1) * t - (y2 - y1) * bend, y1 + (y2 - y1) * t + (x2 - x1) * bend)
            self.add(1, new, min(i / 4, 1.0) if new else 0.0, marks(t))
        self.view, self.pointer = view, pointer
        if new:
            self.picture = new
            self.shown.append(new)

    def effect(self, name, seconds=0.4):
        count = round(seconds * FPS)
        for i in range(1, count + 1):
            self.add(marks=((name, self.pointer, i / count),))

    def result(self, new, do):
        """Shows what the step changed. Says whether there is something new to look at."""
        areas, part = changes(picture(self.picture), picture(new))
        if self.frame and not same(self.frame, picture(self.picture), picture(new)):
            self.frame = ()
        if part > 0.35 or do in ("open", "scroll"):
            self.frame = ()
            self.move(view=ALL, new=new)
            return True
        # A line of text, such as the title of a tab, is no message. Neither is what a message leaves behind.
        areas = [area for area in areas if area[2] - area[0] >= 80 and area[3] - area[1] >= 28 and
                 not any(same(area, picture(new), picture(name)) for name in list(self.shown)[:-1])]
        self.move(new=new)
        if not areas or do == "look":
            return False
        area = max(areas, key=lambda a: (a[2] - a[0]) * (a[3] - a[1]))
        x, y = self.pointer
        far = not (area[0] - 60 <= x <= area[2] + 60 and area[1] - 60 <= y <= area[3] + 60)
        self.frame = area if far and do not in ("type", "key") else ()
        if not visible(area, self.view) or far and self.view == ALL:
            self.move(view=view_of(area))
        return True

    def go(self, x, y):
        """The pointer goes to a place, and the view only when the place is not well visible."""
        place = (x, y, x, y)
        near = self.view[2] >= 1.4 and visible(place, self.view, 0.12)
        self.move(view=None if near else view_of(place), pointer=(float(x), float(y)))

    def act(self, step):
        do = step["do"]
        self.frame, self.pressed = (), None
        if do == "say":
            self.move(view=ALL)
        elif do == "look":
            area = (step["x"], step["y"], step["x"] + step["width"], step["y"] + step["height"])
            self.move(view=view_of(area, 2.0))
            self.frame = area
        elif do in ("click", "move"):
            self.go(step["x"], step["y"])
            if do == "move":
                return self.press()
            self.pressed, count = len(self.frames), step.get("count", 1)
            for _ in range(min(count, 3)):
                self.effect("click" if step.get("button", "left") == "left" else "click other", 0.4 if count == 1 else 0.28)
        elif do == "scroll":
            self.move(view=ALL, pointer=(float(step["x"]), float(step["y"])))
            self.pressed = len(self.frames)
            self.effect(f"scroll {step.get('direction', 'down')}")
        elif do == "drag":
            x1, y1, x2, y2 = (float(step[name]) for name in ("x1", "y1", "x2", "y2"))
            both = (min(x1, x2) - 60, min(y1, y2) - 60, max(x1, x2) + 60, max(y1, y2) + 60)
            self.move(view=None if self.view[2] >= 1.4 and visible(both, self.view) else view_of(both, 1.6), pointer=(x1, y1))
            self.pressed = len(self.frames)
            self.move(pointer=(x2, y2), marks=lambda _: (("drag", (x1, y1), 1.0),))
            self.effect("click", 0.28)
        else:
            self.press()

    def press(self):
        self.pressed = len(self.frames)
        self.hold((COME + BEFORE) / FPS)

    def ticks(self, first=0):
        return sum(frame.ticks for frame in self.frames[first:])


def with_badge(frames, badge, before):
    """Shows what was pressed over these frames: "before" ticks until its effect, and then some more. Only where
    it comes and fades, a long frame becomes short ones."""
    tick, shown, fade = 0, [], before + STAY[badge[0]]
    for frame in frames:
        left = frame.ticks
        while left > 0:
            if tick < COME:
                ticks, strength = 1, (tick + 1) / COME
            elif tick < fade:
                ticks, strength = min(left, fade - tick), 1.0
            elif tick < fade + FADE:
                ticks, strength = 1, 1 - (tick - fade + 1) / (FADE + 1)
            else:
                ticks, strength = left, 0
            shown.append(frame._replace(ticks=ticks, badge=(*badge, strength) if strength else ()))
            tick, left = tick + ticks, left - ticks
    return shown


def badge_of(step):
    """What was pressed: its keys, or the name of the action. A typed text is never known here."""
    do = step["do"]
    if do == "key":
        return "keys", step["keys"]
    if do == "click":
        button, count = step.get("button", "left"), step.get("count", 1)
        words = [{2: "double", 3: "triple"}.get(count, ""), "" if button == "left" else button, "click"]
        return "words", " ".join(filter(None, words)).capitalize()
    if do == "scroll":
        return "words", f"Scroll {NAMES[step.get('direction', 'down')]}"
    return "words", {"type": "Typing…", "drag": "Drag", "move": "Hover", "open": "Open page"}[do]


def plan(steps):
    """Each picture that came before the next step still belongs to this one: a page that loaded slowly, or a
    message that came late."""
    film = Plan(steps[0]["before"])
    number = -1
    for i, step in enumerate(steps):
        if step["do"] == "shot":
            continue
        number += 1
        film.step = number
        start = film.ticks()
        film.hold(0.3 if number else 0.8)  # first the subtitle, and then the motion
        film.act(step)
        pressed, badge = film.pressed, film.pressed is not None and badge_of(step)
        before = film.ticks(pressed) if badge else 0
        results = list(step.get("after", ()))
        for later in steps[i + 1:]:
            results.append(later["before"])
            if later["do"] != "shot":
                break
        for new in results:
            if new != film.picture and film.result(new, step["do"]):
                film.hold(0.9)
        # A person reads about 17 letters in a second.
        read = min(max(1.6, 0.8 + len(step["say"]) / 17), 7)
        rest = max(read - (film.ticks() - start) / FPS, 0.4)
        if badge:  # it is gone before the next step
            rest = max(rest, (before + STAY[badge[0]] + FADE + 3 - film.ticks(pressed)) / FPS)
        film.hold(rest)
        if badge:
            film.frames[pressed:] = with_badge(film.frames[pressed:], badge, before)
    film.frame = ()
    film.move(view=ALL)
    film.hold(1)
    film.add()  # ffmpeg does not know how long the last frame is
    return film.frames


# --- Drawing

class Canvas:
    """A picture that cairo draws on. All of its numbers are double, except for what is an int here."""

    def __init__(self, width, height, data=None):
        self.data = data if data is not None else bytearray(width * height * 4)
        self.width, self.height = width, height
        pixels = (ctypes.c_char * len(self.data)).from_buffer(self.data)
        # 1 is RGB24: blue, green, red and a byte that nobody reads.
        self.surface = CAIRO.cairo_image_surface_create_for_data(pixels, 1, width, height, width * 4)
        self.context = CAIRO.cairo_create(self.surface)

    def __del__(self):
        CAIRO.cairo_destroy(self.context)
        CAIRO.cairo_surface_destroy(self.surface)

    def __getattr__(self, name):
        function = getattr(CAIRO, f"cairo_{name}")
        return lambda *args: function(self.context, *(ctypes.c_double(arg) if isinstance(arg, (int, float)) else arg for arg in args))

    def paint_on(self, other, x=0, y=0, zoom=1.0, alpha=1.0):
        other.save()
        other.scale(zoom, zoom)
        other.set_source_surface(self.surface, x, y)
        CAIRO.cairo_pattern_set_filter(SOURCE(other.context), 4 if zoom != 1 else 3)  # bilinear, nearest
        if alpha < 1:
            other.paint_with_alpha(alpha)
        else:
            other.paint()
        other.restore()

    def text(self, words, x, middle, size, colour, width, lines=1, bold=False, right=False):
        """Pango finds the fonts for all alphabets, and breaks lines. Gives the width in pixels."""
        layout = PANGO.pango_cairo_create_layout(self.context)
        font = PANGO.pango_font_description_from_string(f"DejaVu Sans {'Bold ' if bold else ''}{size}px".encode())
        PANGO.pango_layout_set_font_description(layout, font)
        PANGO.pango_layout_set_text(layout, words.encode("utf-8", "replace"), -1)
        PANGO.pango_layout_set_width(layout, width * 1024)
        PANGO.pango_layout_set_wrap(layout, 2)  # between words, or in a word that is too long
        PANGO.pango_layout_set_height(layout, -lines)
        PANGO.pango_layout_set_ellipsize(layout, 3)  # at the end
        w, h = ctypes.c_int(), ctypes.c_int()
        PANGO.pango_layout_get_pixel_size(layout, ctypes.byref(w), ctypes.byref(h))
        if colour:  # without one, it only measures
            self.set_source_rgb(*colour)
            self.move_to(x - w.value if right else x, middle - h.value / 2)
            PANGO.pango_cairo_show_layout(self.context, layout)
        PANGO.pango_font_description_free(font)
        GLIB.g_object_unref(layout)
        return w.value

    def box(self, x, y, width, height, radius):
        self.new_path()
        for i, (cx, cy) in enumerate(((x + width - radius, y + radius), (x + width - radius, y + height - radius),
                                      (x + radius, y + height - radius), (x + radius, y + radius))):
            self.arc(cx, cy, radius, (i - 1) * math.pi / 2, i * math.pi / 2)
        self.close_path()


SOURCE = CAIRO.cairo_get_source
SOURCE.restype = Pointer


def caption(steps, number, title):
    """The band below the screen, so that a subtitle never hides the app."""
    band = Canvas(WIDTH, BAND)
    band.set_source_rgb(0.07, 0.08, 0.1)
    band.paint()
    name = band.text(title, WIDTH - 28, BAND / 2, 20, (0.6, 0.64, 0.7), 300, 2, right=True) if title else 0
    chip = f"{number + 1}/{len(steps)}"
    width = 30 + 17 * len(chip)
    band.set_source_rgb(*BLUE)
    band.box(24, BAND / 2 - 22, width, 44, 22)
    band.fill()
    band.text(chip, 24 + (width - 14.5 * len(chip)) / 2, BAND / 2, 22, (1, 1, 1), 300, bold=True)
    band.text(steps[number]["say"], 44 + width, BAND / 2, 29, (1, 1, 1), WIDTH - 44 - width - 28 - (name + 30 if name else 0), 2)
    # A thin line that shows how far the video is.
    band.set_source_rgb(*BLUE)
    band.rectangle(0, 0, WIDTH * (number + 1) / len(steps), 3)
    band.fill()
    return band


def draw_pointer(canvas, x, y, size):
    canvas.new_path()
    for px, py in ((0, 0), (0, 17), (4, 13.2), (6.6, 19.2), (9.4, 18), (6.8, 12.2), (12.2, 12.2)):
        canvas.line_to(x + px * size, y + py * size)
    canvas.close_path()
    canvas.set_source_rgb(0.05, 0.05, 0.05)
    canvas.fill_preserve()
    canvas.set_source_rgb(1, 1, 1)
    canvas.set_line_width(1.3 * size)
    canvas.stroke()


def draw_mark(canvas, name, place, t, pointer, on_canvas):
    x, y = on_canvas(place)
    if name == "frame":
        right, bottom = on_canvas(place[2:])
        canvas.set_source_rgb(*ORANGE)
        canvas.set_line_width(5)
        canvas.box(x - 8, y - 8, right - x + 16, bottom - y + 16, 12)
        canvas.stroke()
    elif name == "drag":
        canvas.set_source_rgba(*BLUE, 0.7)
        canvas.set_line_width(6)
        canvas.move_to(x, y)
        canvas.line_to(*pointer)
        canvas.stroke()
        canvas.arc(x, y, 9, 0, 2 * math.pi)
        canvas.fill()
    elif name.startswith("scroll"):
        turn = {"down": 0, "left": 90, "up": 180, "right": 270}[name.split()[1]] * math.pi / 180
        for i in range(3):
            canvas.save()
            canvas.translate(x + 50, y + 20)
            canvas.rotate(turn)
            canvas.set_source_rgba(*BLUE, max(0.15, 1 - abs(t * 3 - i - 0.5)))
            canvas.set_line_width(7)
            canvas.move_to(-14, i * 16 - 22)
            canvas.line_to(0, i * 16 - 10)
            canvas.line_to(14, i * 16 - 22)
            canvas.stroke()
            canvas.restore()
    elif name.startswith("click"):
        colour = BLUE if name == "click" else ORANGE
        canvas.set_source_rgba(*colour, 0.35 * (1 - t))
        canvas.arc(x, y, 12 + 40 * t, 0, 2 * math.pi)
        canvas.fill_preserve()
        canvas.set_source_rgba(*colour, 1 - t * t)
        canvas.set_line_width(5)
        canvas.stroke()


def cap(key):
    """What stands on a key: "Page Up" for Page_Up, and "A" for a."""
    key = re.sub("_[LR]$", "", key)
    return NAMES.get(key.lower()) or (key.upper() if len(key) == 1 else key[0].upper() + key[1:].replace("_", " "))


def draw_plate(canvas, x, y, width, height, radius):
    canvas.box(x, y, width, height, radius)
    canvas.set_source_rgba(0.07, 0.08, 0.1, 0.85)
    canvas.fill_preserve()
    canvas.set_source_rgba(1, 1, 1, 0.35)  # so that it has an edge on a dark page too
    canvas.set_line_width(1.5)
    canvas.stroke()


def draw_badge(canvas, kind, text, strength):
    """What was pressed, in the top right corner, at the same place in each view. The page shows through."""
    x, y, height = WIDTH - 24, 24, 52
    canvas.push_group()
    if kind == "words":  # plain and round, so that nobody takes it for a key
        width = canvas.text(text, 0, 0, 25, None, 400) + 48
        draw_plate(canvas, x - width, y, width, height, height / 2)
        canvas.text(text, x - width + 24, y + height / 2, 25, (1, 1, 1), 400)
        text = ""
    for press in reversed(text.split()):
        caps = [cap(key) for key in press.split("+") if key]
        widths = [max(canvas.text(each, 0, 0, 25, None, 400, bold=True) + 32, height) for each in caps]
        full = x < WIDTH - 24 and x - sum(widths) - 6 * len(widths) < WIDTH / 3
        if full:  # the last ones are enough
            caps, widths = ["…"], [height]
        for each, width in zip(reversed(caps), reversed(widths)):
            x -= width
            draw_plate(canvas, x, y, width, height, 10)
            canvas.text(each, x + (width - canvas.text(each, 0, 0, 25, None, 400, bold=True)) / 2, y + height / 2, 25, (1, 1, 1), 400, bold=True)
            x -= 6
        if full:
            break
        x -= 18
    canvas.pop_group_to_source()
    canvas.paint_with_alpha(0.8 * strength)


@functools.lru_cache(1)
def background(old, new, mix, view):
    """To make a picture bigger takes the most time, so this one stays while only the pointer moves."""
    x, y, zoom = view
    canvas = Canvas(WIDTH, HEIGHT)
    if mix < 1:
        screen(old).paint_on(canvas, -x, -y, zoom)
    if mix > 0:
        screen(new).paint_on(canvas, -x, -y, zoom, mix)
    return canvas


def draw(canvas, frame, bands):
    x, y, zoom = frame.view
    background(frame.old, frame.new, frame.mix, frame.view).paint_on(canvas)

    def on_canvas(place):
        return (place[0] - x) * zoom, (place[1] - y) * zoom

    canvas.save()
    canvas.rectangle(0, 0, WIDTH, HEIGHT)
    canvas.clip()
    pointer = on_canvas(frame.pointer)
    for name, place, t in frame.marks:
        draw_mark(canvas, name, place, t, pointer, on_canvas)
    pressed = any(name.startswith("click") and t < 0.5 or name == "drag" for name, _, t in frame.marks)
    draw_pointer(canvas, *pointer, (1.5 if pressed else 1.75) * zoom ** 0.4)
    if frame.badge:
        draw_badge(canvas, *frame.badge)
    canvas.restore()
    bands(frame.step).paint_on(canvas, 0, HEIGHT)


@functools.lru_cache(3)
def screen(name):
    return Canvas(WIDTH, HEIGHT, bytearray(picture(name)))


def late(frames):
    """For setpts: how many ticks each frame comes later than its number. A tree, because ffmpeg allows only
    100 levels."""
    steps, tick = [], 0
    for i, frame in enumerate(frames):
        if not steps or steps[-1][1] != tick - i:
            steps.append((i, tick - i))
        tick += frame.ticks

    def tree(part):
        if len(part) == 1:
            return str(part[0][1])
        half = len(part) // 2
        return f"if(lt(N\\,{part[half][0]})\\,{tree(part[:half])}\\,{tree(part[half:])})"
    return tree(steps)


def moving(frames):
    """For x264: while the view moves, nobody can read, so those frames get fewer bits. The one after them is
    sharp again."""
    zones = []
    for i, (before, frame, after) in enumerate(zip(frames, frames[1:], frames[2:]), 1):
        if before.view != frame.view != after.view:
            if zones and zones[-1][1] == i - 1:
                zones[-1][1] = i
            else:
                zones.append([i, i])
    return "/".join(f"{first},{last},b=0.25" for first, last in zones)


def main():
    with open(f"{sys.argv[1]}/steps") as file:
        head, *steps = map(json.loads, file)
    frames = plan(steps)
    named = [step for step in steps if step["do"] != "shot"]
    bands = functools.lru_cache(2)(lambda number: caption(named, number, head["title"]))
    zones = moving(frames)
    # Browsers take the colours of a video of this size as BT.709.
    encoder = subprocess.Popen(
        ["@ffmpeg@", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "bgr0", "-s", f"{WIDTH}x{HEIGHT + BAND}", "-r", str(FPS),
         "-i", "-", "-vf", f"setpts=(N+{late(frames)})/{FPS}/TB,scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
         "-fps_mode", "vfr", "-c:v", "libx264", "-preset", "veryfast", "-crf", "28", *(["-x264-params", f"zones={zones}"] if zones else []), "-colorspace", "bt709", "-color_primaries", "bt709",
         "-color_trc", "bt709", "-movflags", "+faststart", f"{sys.argv[1]}/video.mp4"], stdin=subprocess.PIPE)
    canvas, last = Canvas(WIDTH, HEIGHT + BAND), None
    try:
        for frame in frames:
            if frame._replace(ticks=0) != last:
                draw(canvas, frame, bands)
                last = frame._replace(ticks=0)
            encoder.stdin.write(canvas.data)
        encoder.stdin.close()
    except BrokenPipeError:  # ffmpeg says why
        pass
    if encoder.wait() != 0:
        sys.exit("ffmpeg failed")
    print(round(sum(frame.ticks for frame in frames) / FPS))


if __name__ == "__main__":
    main()
