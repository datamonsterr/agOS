"""Asks the X server for its frames, like an app that waits for each one before it draws the next.
Chromium without a graphics card has a clock of its own, so a page alone does not show a slow screen."""
import socket, struct, sys, time
connection = socket.socket(socket.AF_UNIX)
connection.connect(sys.argv[1])
connection.settimeout(3)
read = connection.makefile("rb").read
connection.sendall(struct.pack("<BxHHHHxx", 108, 11, 0, 0, 0))
setup = read(struct.unpack("<6xH", read(8))[0] * 4)
vendor, formats = struct.unpack("<16xH3xB", setup[:22])
new_id = struct.unpack("<I", setup[4:8])[0]
root = struct.unpack("<I", setup[32 + (vendor + 3) // 4 * 4 + formats * 8:][:4])[0]
connection.sendall(struct.pack("<BxHHxx8s", 98, 4, 7, b"Present"))
present = read(32)[9]
connection.sendall(struct.pack("<BBHIII", present, 3, 4, new_id, root, 2))
def frame(number):
    connection.sendall(struct.pack("<BBHII4xQQQ", present, 2, 10, root, 1, number, 0, 0))
    return struct.unpack("<32xQ", read(40))[0]
now = frame(0)
start = time.monotonic()
seen = frame(now + 30)
rate = (seen - now) / (time.monotonic() - start)
print(f"{rate:.0f} frames a second")
assert rate >= 30
