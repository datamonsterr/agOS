# shellcheck shell=bash disable=SC2034,SC2154
# The screen of a box, as an agent and a person use it. The page dev/tests/screen.html says in its title
# what arrived. dev/vm runs this.
builds=()

# Commands for the agent in the VM.
helpers='set -eu; cd ~/dev/app
# The middle of the area with this colour, as an agent sees it in the picture.
place() {
  agos box shot /tmp/place.ppm >/dev/null
  python3 -c "
import sys
data, colour = open(\"/tmp/place.ppm\", \"rb\").read()[-1440 * 900 * 3:], bytes.fromhex(sys.argv[1])
at = lambda x, y: data[(y * 1440 + x) * 3:(y * 1440 + x) * 3 + 3] == colour
first = next(i for i in range(0, len(data), 3) if data[i:i + 3] == colour) // 3
x, y = first % 1440, first // 1440
width = next(n for n in range(1441) if not at(x + n, y))
height = next(n for n in range(901) if not at(x, y + n))
print(x + width // 2, y + height // 2)" "$1"
}
title() {
  for _ in $(seq 40); do agos box windows | grep -F "$1" && return; sleep 0.1; done
  echo "the title is not: $1"; agos box windows; return 1
}
page() { agos box key ctrl+l; agos box type "file://$PWD/screen.html$1"; agos box key Return; title "${2:-start}"; }
'
as_agent() { in_vm "$helpers $1"; }

picture_is_fast() {
  as_agent 'for i in 1 2 3 4 5; do
      start=${EPOCHREALTIME/./}
      agos box shot >/dev/null
      ms=$(((${EPOCHREALTIME/./} - start) / 1000))
      echo "picture $i: $ms ms"
      ((ms <= 5 * '"${AGOS_TIME_PERCENT:-100}"')) || slow=1
    done
    [[ -z ${slow:-} ]]'
}
page_moves() {
  # The first number is from the start of the page.
  as_agent 'page "?speed" "frames a second"; sleep 4.5
    agos box windows
    (($(agos box windows | grep -oE "[0-9]+ frames" | cut -d" " -f1) >= 30))'
}
app_gets_frames() { as_agent 'python3 ../frames.py ~/.local/share/agos-box/live/*/x/X1'; }
mouse_works() {
  as_agent 'page "?mouse"; button=$(place 12ab34)
    agos box click $button left 2; title "double click"
    sleep 0.6 # or the browser sees three clicks in a row
    agos box click $button; title clicked
    agos box click $button right; title "right click"
    agos box scroll $button; title "scrolled down"
    agos box scroll $button up; title "scrolled up"
    from=($(place 3412ab))
    agos box drag ${from[@]} $((from[0] + 300)) $((from[1] + 100)); title "dragged 300 100"
    to=($(place 3412ab)); echo "${from[@]} -> ${to[@]}"
    ((to[0] == from[0] + 300 && to[1] == from[1] + 100))'
}
keyboard_works() {
  as_agent 'page "?keyboard"; agos box click $(place ab1234)
    agos box type "Hello, 100% ~/a_b"; title "typed Hello, 100% ~/a_b "
    agos box key "ctrl+a BackSpace"
    agos box type "Tiếng Việt, größer, 日本, 5 €"; title "typed Tiếng Việt, größer, 日本, 5 € "
    agos box type "
"; title "entered Tiếng Việt, größer, 日本, 5 € "'
}
# The same tools for Claude Code and Codex, without a shell.
mcp_works() {
  as_agent 'page "?mcp"; read -r x y <<<"$(place 12ab34)"
    request() { echo "{\"jsonrpc\": \"2.0\", \"id\": $1, \"method\": \"$2\", \"params\": ${3:-{\}}}"; }
    { request 1 initialize; request 2 tools/list
      request 3 tools/call "{\"name\": \"screenshot\"}"
      request 4 tools/call "{\"name\": \"click\", \"arguments\": {\"x\": $x, \"y\": $y}}"
      request 5 tools/call "{\"name\": \"launch\", \"arguments\": {\"command\": \"no-such-program\"}}"
      request 6 tools/call "{\"name\": \"click\", \"arguments\": {\"x\": -5, \"y\": 1}}"; } | agos box mcp >/tmp/replies
    cut -c1-300 /tmp/replies
    reply() { jq -e "select(.id == $1).result | $2" /tmp/replies >/dev/null || { echo "reply $1 is wrong"; return 1; }; }
    reply 1 ".instructions | contains(\"agos box\")"
    reply 2 "[.tools[].name] | contains([\"screenshot\", \"click\", \"type\", \"key\", \"drag\", \"open\", \"launch\"])"
    reply 3 ".content[0].mimeType == \"image/png\""
    jq -r "select(.id == 3).result.content[0].data" /tmp/replies | base64 -d | file - | grep "1440 x 900"
    title clicked
    reply 6 .isError
    codex mcp list | grep -E "^box .*agos-box"'
}
# A person with a VNC viewer, over the connection that "agos box watch" names.
person_takes_over() {
  as_agent 'page "?person"; button=$(place 12ab34)
    agos box watch | tee /tmp/watch
    python3 - $button $(grep -oE "5901:[^ ]+" /tmp/watch | cut -d: -f2) <<"PY"
import socket, struct, sys, time
x, y, path = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
connection = socket.socket(socket.AF_UNIX)
connection.connect(path)
screen, send = connection.makefile("rb"), connection.sendall
number = lambda format: struct.unpack(format, screen.read(struct.calcsize(format)))
screen.read(12); send(b"RFB 003.008\n")
screen.read(screen.read(1)[0]); send(b"\1")
assert number(">I") == (0,)
send(b"\1")
width, height = number(">HH")
screen.read(16); screen.read(number(">I")[0])
send(struct.pack(">BxHi", 2, 1, 0))
def picture(changes):
    """Waits for the next picture, and gives the number of its pixels."""
    send(struct.pack(">BBHHHH", 3, changes, 0, 0, width, height))
    while True:
        kind = screen.read(1)[0]
        if kind == 0:
            pixels = 0
            for _ in range(number(">xH")[0]):
                *_, w, h, _ = number(">HHHHi")
                pixels += w * h
                screen.read(w * h * 4)
            return pixels
        if kind == 3:
            screen.read(number(">3xI")[0])
assert picture(0) == 1440 * 900
end, count = time.monotonic() + 2, 0
while time.monotonic() < end:
    picture(1); count += 1
print(count // 2, "pictures a second for the person")
assert count >= 20
for pressed in (0, 1, 0):
    send(struct.pack(">BBHH", 5, pressed, x, y)); time.sleep(0.1)
PY
    title clicked'
}
watching_is_a_use() {
  as_agent 'timeout 4 agos box watch --stay "$(agos box list | cut -f1)" & sleep 1
    touch -d "-31 minutes" ~/.local/share/agos-box/live/*/used
    systemctl --user start agos-box-clean
    agos box list | grep MB; wait'
}

tests() {
  in_vm 'mkdir -p ~/dev/app && git -C ~/dev/app init -q && cat >~/dev/app/screen.html' <dev/tests/screen.html
  in_vm 'cat >~/dev/frames.py' <dev/tests/frames.py
  expect S8.2 "a page opens in the browser" as_agent 'agos box open "file://$PWD/screen.html"; title start'
  expect S8.2 "a picture takes 0.5 s or less" picture_is_fast
  expect S8.2 "a page moves at 30 frames a second when nobody watches" page_moves
  expect S8.2 "an app that waits for each frame gets 30 a second when nobody watches" app_gets_frames
  expect S8.2 "the mouse clicks, scrolls and drags" mouse_works
  expect S8.2 "the keyboard types, also other alphabets" keyboard_works
  expect S8.2 "Claude Code and Codex have the same as tools" mcp_works
  expect S8.2 "a person watches and takes over" person_takes_over
  expect S8.2 "a box that a person watches does not end" watching_is_a_use
  timed "screen"
}
