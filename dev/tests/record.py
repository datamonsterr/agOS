"""Looks at the pixels of the video that dev/tests/record.sh made. "read" decodes it once and keeps what the
other checks need: python3 record.py read FFMPEG VIDEO, and then python3 record.py CHECK."""
import functools
import json
import re
import subprocess
import sys

WIDTH, SCREEN, HEIGHT = 1440, 900, 1000
KEPT = "/tmp/video.json"
COLOURS = {"button": 0x12AB34, "box": 0x3412AB, "message": 0xC81EC8, "frame": 0xFF8C1A, "trace": 0x69ADFF, "field": 0xAB1234}
GRID = 4  # looks at every 4th pixel of every 4th row


@functools.lru_cache(None)
def name(pixel):
    """The colour that a pixel nearly has. A video changes each a little."""
    for each, colour in COLOURS.items():
        if all(abs((pixel >> shift & 255) - (colour >> shift & 255)) <= 14 for shift in (16, 8, 0)):
            return each
    return None


def describe(step, frame):
    """Where each colour is: left, top, right, bottom, and the number of its points."""
    found = {}
    for y in range(0, SCREEN, GRID):
        row = frame[y * WIDTH:(y + 1) * WIDTH:GRID].tolist()
        for pixel in set(row):
            if each := name(pixel & 0xFFFFFF):
                left, right = row.index(pixel) * GRID, (len(row) - row[::-1].index(pixel)) * GRID
                old = found.get(each, (left, y, right, y, 0))
                found[each] = (min(old[0], left), old[1], max(old[2], right), y + GRID, old[4] + row.count(pixel))
    return {"step": step, **{each: found.get(each) for each in COLOURS}}


def corner(frame):
    """The top right corner, where the pressed keys are: how light it is, and the right and the top edge of a dark plate."""
    def light(x, y):
        return frame[y * WIDTH + x] >> 8 & 255

    points = sorted(light(x, y) for y in range(28, 74, 3) for x in range(1330, 1412, 3))
    return {"light": points[len(points) // 2], "right": next((x for x in range(WIDTH - 1, 1200, -1) if light(x, 50) < 150), None),
            "top": next((y for y in range(100) if light(1371, y) < 150), None)}


def last_of(step, frame):
    """For the last frame of a step also the tip of the pointer in the button, and the size of the subtitle."""
    found = describe(step, frame)
    if found["button"]:
        left, top, right, bottom, _ = found["button"]
        # The highest pixel that is not green.
        found["tip"] = next(((x, y) for y in range(top + 12, bottom - 12) for x in range(left + 12, right - 12)
                             if any(abs((frame[y * WIDTH + x] >> shift & 255) - (0x12AB34 >> shift & 255)) > 60 for shift in (16, 8, 0))), None)
    # The subtitle is right of the number, and left of the title.
    white = [(x, y) for y in range(SCREEN + 10, HEIGHT) for x in range(140, 1100) if frame[y * WIDTH + x] >> 8 & 255 > 170]
    found["text"] = [len(white), min(white)[0], max(white)[0]] if white else None
    return found


def read(ffmpeg, video):
    info = subprocess.run([ffmpeg, "-i", video, "-vf", "showinfo", "-fps_mode", "passthrough", "-f", "null", "-"], capture_output=True, text=True).stderr
    with open(video, "rb") as file:
        data = file.read()
    kept = {"stream": re.search(r"Video: .*", info)[0], "times": [float(t) for t in re.findall(r"pts_time:([\d.]+)", info)],
            "index first": 0 < data.find(b"moov") < data.find(b"mdat"), "frames": [], "end": {}}
    decoder = subprocess.Popen([ffmpeg, "-loglevel", "error", "-i", video, "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "bgr0", "-"],
                               stdout=subprocess.PIPE)
    ends, step = {}, 0
    while frame := decoder.stdout.read(WIDTH * HEIGHT * 4):
        frame = memoryview(frame).cast("I")
        # The line over the subtitle shows how far the video is.
        line = frame[(SCREEN + 1) * WIDTH:(SCREEN + 2) * WIDTH].tolist()
        # A frame in the middle of a motion can lose a part of the line.
        step = max(step, round(sum(pixel & 255 > 150 for pixel in line) / WIDTH * 10))
        kept["frames"].append({**describe(step, frame), **corner(frame)})
        ends[step] = frame
    kept["end"] = {step: last_of(step, frame) for step, frame in ends.items()}
    with open(KEPT, "w") as file:
        json.dump(kept, file)


def main(check):
    with open(KEPT) as file:
        video = json.load(file)
    frames, end = video["frames"], {int(step): frame for step, frame in video["end"].items()}
    assert list(end) == list(range(1, 11)), f"the steps in the video: {list(end)}"

    def wide(place):
        return place[2] - place[0] if place else 0

    if check == "format":
        gaps = [b - a for a, b in zip(video["times"], video["times"][1:])]
        print(video["stream"], f"{video['times'][-1]} s, {len(gaps) + 1} frames, the longest {max(gaps)} s")
        assert "h264" in video["stream"] and "yuv420p" in video["stream"] and "bt709" in video["stream"]
        assert "1440x1000" in video["stream"] and video["index first"]
        assert 15 < video["times"][-1] < 60 and 0 < min(gaps) and max(gaps) <= 1.001
    elif check == "subtitles":
        texts = {step: end[step]["text"] for step in end}
        print(texts)
        assert all(text and text[0] > 200 for text in texts.values())
        assert len({tuple(text) for text in texts.values()}) >= 9  # two of them are "Click"-like, but never the same
        # The same letters with and without marks are equally wide. A wrong alphabet or a missing letter is not.
        (more, left, right), (less, left2, right2) = texts[2], texts[10]
        assert more > less * 1.05 and abs((right - left) - (right2 - left2)) <= 6
    elif check == "click":
        place, (x, y) = end[2]["button"], end[2]["tip"]
        print("button", place, "pointer", x, y, "at the end", end[10]["button"])
        assert wide(place) >= 200 * 1.5 and abs(wide(end[10]["button"]) - 200) <= 8
        assert abs(x - (place[0] + place[2]) / 2) <= 8 and abs(y - (place[1] + place[3]) / 2) <= 8
    elif check == "drag":
        traces = [frame["trace"] for frame in frames if frame["step"] == 5]
        longest = max(traces, key=lambda place: place[4] if place else 0)
        print("trace", longest, "elsewhere", [frame["trace"] for frame in frames if frame["step"] in (1, 4)])
        assert longest and wide(longest) >= 400
    elif check == "look":
        place, frame = end[8]["box"], end[8]["frame"]
        print("box", place, "frame", frame)
        assert wide(place) >= 100 * 1.5 and frame and frame[0] < place[0] and frame[2] > place[2]
    elif check == "message":
        found = [frame for frame in frames if frame["step"] == 9 and frame["message"]]
        assert found, "the message is not in its step"
        best = found[-1]  # the view moves in the ones before
        print("message", best["message"], "frame", best["frame"], "at the end", end[10]["message"])
        left, top, right, bottom, _ = best["message"]
        assert right - left >= 300 * 1.5 and bottom - top >= 60 * 1.5 and right < WIDTH - 8 and bottom < SCREEN - 8
        assert best["frame"] and best["frame"][0] < left and best["frame"][3] > bottom and not end[10]["message"]
    elif check == "badge":
        def seen(step):
            """The seconds of each frame of a step, how dark the corner is, and the frame."""
            shown = [(time, frame) for time, frame in zip(video["times"], frames) if frame["step"] == step]
            page = shown[-1][1]["light"]
            assert page > 190, f"in step {step}, the badge stays"
            # The plate is nearly black: 20. What is left of the page says how much of it shows through.
            return [(round(time - shown[0][0], 2), round((page - frame["light"]) / (page - 20), 2), frame) for time, frame in shown]

        for step in (8, 10):
            assert max(part for _, part, _ in seen(step)) <= 0.1, f"step {step} presses nothing"
        there = {}
        for step in (2, 3, 4, 5, 6, 7):  # a click, a key, a text, a drag, a scroll, and keys on the whole screen
            all_of_it = seen(step)
            print("step", step, "seconds and opacity:", [each[:2] for each in all_of_it])
            most = max(part for _, part, _ in all_of_it)
            full = [each for each in all_of_it if each[1] > most - 0.06]
            begin = min(time for time, part, _ in all_of_it if part > 0.2)
            print("most", most, "edges", full[0][2]["right"], full[0][2]["top"])
            assert 0.45 <= most <= 0.8, "the page must show through"
            assert abs(full[0][2]["right"] - 1415) <= 4 and abs(full[0][2]["top"] - 24) <= 4, "not at its place"
            assert begin >= 0.2 and full[0][0] - begin <= 0.12, "it comes too early or too slowly"
            fading = [each for each in all_of_it if full[-1][0] < each[0] and each[1] > 0.04]
            parts = [part for _, part, _ in fading]
            assert len(parts) >= 5 and parts == sorted(parts, reverse=True), "it does not fade"
            assert 0.75 <= fading[0][0] - full[0][0] <= (2.4 if step == 5 else 1.6), "it goes too early or too late"
            there[step] = begin, full[0][0], full[-1][0], all_of_it

        def effect(step, done):
            return next((time for time, _, frame in there[step][3] if done(frame)), 0)

        # The page was scrolled, so the button comes back with the effect of the keys. The dots cover a part of the field.
        most = max(frame["field"][4] for _, _, frame in there[4][3])
        effects = {7: effect(7, lambda frame: frame["button"]), 4: effect(4, lambda frame: frame["field"][4] < most - 90)}
        print("full at", {step: there[step][1] for step in effects}, "and the effect at", effects)
        for step, time in effects.items():
            assert time - there[step][1] >= 0.2, "it must show before its effect"
        # A click shows when the pointer and the view are there, and a drag as long as it moves.
        near = effect(2, lambda frame: wide(frame["button"]) >= wide(end[2]["button"]) - 8)
        moves = [time for time, _, frame in there[5][3] if wide(frame["trace"]) > 60]
        print("the view arrives at", near, "the click shows at", there[2][0], "the drag moves", moves[0], "to", moves[-1])
        assert near <= there[2][0] <= near + 0.2, "a click shows when the pointer is there"
        assert there[5][0] <= moves[0] and moves[-1] <= there[5][2], "the drag must show all the time"
    else:
        raise SystemExit(f"no check {check}")


if sys.argv[1] == "read":
    read(*sys.argv[2:])
else:
    main(sys.argv[1])
