# shellcheck shell=bash disable=SC2034,SC2154
# Browser CDP, host-to-box port forwarding, and opt-in persistent profiles. dev/vm runs this.
builds=()
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

cdp_works() {
  as_agent 'agos box open "data:text/html,<title>cdp test</title>"
    info=""
    for _ in $(seq 80); do
      if info=$(agos box cdp 2>/dev/null); then break; fi
      sleep 0.1
    done
    [[ -n $info ]] || { agos box cdp; return 1; }
    echo "$info"
    url=$(jq -r .url <<<"$info")
    ws=$(jq -r .webSocketDebuggerUrl <<<"$info")
    [[ $url == http://127.0.0.1:* && $ws == ws://127.0.0.1:* ]]
    curl -fsS "$url/json/version" | jq -e ".Browser and .webSocketDebuggerUrl"
    python3 - "$ws" <<"PY"
import base64, hashlib, json, os, socket, struct, sys, urllib.parse
u = urllib.parse.urlparse(sys.argv[1])
s = socket.create_connection((u.hostname, u.port), timeout=5)
key = base64.b64encode(os.urandom(16)).decode()
req = (
    f"GET {u.path} HTTP/1.1\r\n"
    f"Host: {u.netloc}\r\n"
    "Upgrade: websocket\r\n"
    "Connection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\n"
    "Sec-WebSocket-Version: 13\r\n\r\n"
)
s.sendall(req.encode())
buf = b""
while b"\r\n\r\n" not in buf:
    chunk = s.recv(4096)
    if not chunk:
        raise RuntimeError("EOF during WS handshake")
    buf += chunk
head, rest = buf.split(b"\r\n\r\n", 1)
assert b"101 " in head.splitlines()[0], head.splitlines()[0]
expected = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest())
assert expected in head, "bad Sec-WebSocket-Accept"

payload = json.dumps({"id": 1, "method": "Browser.getVersion"}).encode()
mask = os.urandom(4)
frame = bytearray([0x81, 0x80 | len(payload)]) + mask + bytearray(b ^ mask[i % 4] for i, b in enumerate(payload))
s.sendall(frame)

def read_exact(n):
    global rest
    while len(rest) < n:
        chunk = s.recv(65536)
        if not chunk:
            raise RuntimeError("EOF reading WS frame")
        rest += chunk
    out, rest = rest[:n], rest[n:]
    return out

b0, b1 = read_exact(2)
length = b1 & 0x7F
if length == 126:
    length = struct.unpack("!H", read_exact(2))[0]
elif length == 127:
    length = struct.unpack("!Q", read_exact(8))[0]
body = read_exact(length)
msg = json.loads(body.decode())
print("CDP WS reply:", msg)
assert msg["id"] == 1 and "product" in msg["result"], msg
s.close()
PY'
}

chromium_sandbox_with_cdp() {
  as_agent 'agos box open "data:text/html,<title>sandbox cdp</title>"
    for _ in $(seq 50); do agos box windows | grep "sandbox cdp" && break; sleep 0.1; done
    sudo bash' <<'EOF'
    browser='' pages=()
    for process in /proc/[0-9]*; do
      [[ $(readlink "$process/exe") == */chromium ]] || continue
      command=$(tr '\0' ' ' <"$process/cmdline")
      [[ $command != *--no-sandbox* ]] || { echo "$command"; exit 1; }
      state="$(awk '/^Seccomp_filters:/ {print $2}' "$process/status") $(readlink "$process/ns/pid")"
      case $command in
        *--type=renderer*) pages+=("$state") ;;
        *--type=*) ;;
        *) browser=$state ;;
      esac
    done
    echo "browser: $browser"
    printf 'page: %s\n' "${pages[@]}"
    [[ -n $browser && ${#pages[@]} -gt 0 ]] || exit 1
    for page in "${pages[@]}"; do ((${page% *} > ${browser% *})) && [[ ${page#* } != "${browser#* }" ]] || exit 1; done
EOF
}

two_boxes_forward_3000() {
  as_agent 'git worktree add -q ../app-two
    for app in app app-two; do
      cd ~/dev/$app
      echo "from-$app" >who.txt
      agos box run --detach -- python3 -m http.server 3000
      agos box run -- curl -fsS --retry 10 --retry-connrefused --retry-delay 0.2 http://127.0.0.1:3000/who.txt >/dev/null
    done
    cd ~/dev/app
    s=${EPOCHREALTIME/./}
    a1=$(agos box forward 3000)
    ms=$(((${EPOCHREALTIME/./} - s) / 1000))
    echo "--    forward setup (box 1): $ms ms -> $a1"
    cd ~/dev/app-two
    a2=$(agos box forward 3000)
    echo "--    forward setup (box 2): -> $a2"
    [[ $a1 != "$a2" ]]
    [[ $(curl -fsS "http://$a1/who.txt") == "from-app" ]]
    [[ $(curl -fsS "http://$a2/who.txt") == "from-app-two" ]]
    s=${EPOCHREALTIME/./}
    for _ in $(seq 1 10); do curl -fsS "http://$a1/who.txt" >/dev/null; done
    ms=$(((${EPOCHREALTIME/./} - s) / 10000))
    echo "--    forward http avg (10 req): $ms ms"
    cd ~/dev/app
    agos box forward --list | tee /dev/stderr | grep -q "^3000	$a1$"
    agos box forward --stop 3000
    ! curl -fsS --max-time 1 "http://$a1/who.txt" 2>/dev/null
    agos box rm
    cd ~/dev/app-two
    agos box rm
    cd ~/dev/app
    rm -f who.txt
    git worktree remove --force ../app-two
    git branch -q -D app-two' && nothing_left
}

forward_cleans_on_rm() {
  as_agent 'agos box run --detach -- python3 -m http.server 3000
    agos box run -- curl -fsS --retry 10 --retry-connrefused --retry-delay 0.2 http://127.0.0.1:3000/ >/dev/null
    addr=$(agos box forward 3000)
    curl -fsS "http://$addr/" >/dev/null
    agos box rm
    ! curl -fsS --max-time 1 "http://$addr/" 2>/dev/null' && nothing_left
}

forward_stay_exits_on_rm() {
  as_agent 'agos box run --detach -- python3 -m http.server 3000
    agos box run -- curl -fsS --retry 10 --retry-connrefused --retry-delay 0.2 http://127.0.0.1:3000/ >/dev/null
    agos box forward --stay 3000 >/tmp/fwd-stay.out &
    pid=$!
    for _ in $(seq 50); do [[ -s /tmp/fwd-stay.out ]] && break; sleep 0.1; done
    addr=$(cat /tmp/fwd-stay.out)
    [[ $addr == 127.0.0.1:* ]]
    curl -fsS "http://$addr/" >/dev/null
    agos box rm
    wait "$pid" || true
    rm -f /tmp/fwd-stay.out' && nothing_left
}

ephemeral_by_default() {
  as_agent 'agos box rm || true
    rm -rf ~/.local/share/agos-box-profiles
    agos box run -- sh -c "mkdir -p ~/.config/chromium-box && echo temp >~/.config/chromium-box/marker"
    [[ ! -e ~/.local/share/agos-box-profiles ]]
    agos box rm
    agos box run -- sh -c "test ! -e ~/.config/chromium-box/marker"
    [[ ! -e ~/.local/share/agos-box-profiles ]]
    agos box rm'
}

persistent_profile_works() {
  as_agent 'agos box rm || true
    rm -rf ~/.local/share/agos-box-profiles
    ! agos box --profile "../bad" run -- true 2>/dev/null
    agos box --profile testprof open "data:text/html,<title>prof 1</title>"
    for _ in $(seq 50); do agos box windows | grep "prof 1" && break; sleep 0.1; done
    agos box run -- sh -c "echo persisted >~/.config/chromium-box/marker"
    agos box list | tee /dev/stderr | grep -q "profile:testprof"
    ! agos box --profile otherprof run -- true 2>/dev/null
    agos box rm
    test -f ~/.local/share/agos-box-profiles/testprof/marker
    [[ $(cat ~/.local/share/agos-box-profiles/testprof/marker) == persisted ]]
    # Fresh box reuses the profile cleanly even if SingletonLock was left behind
    ln -sf box-1 ~/.local/share/agos-box-profiles/testprof/SingletonLock
    agos box --profile testprof open "data:text/html,<title>prof 2</title>"
    for _ in $(seq 50); do agos box windows | grep "prof 2" && break; sleep 0.1; done
    [[ $(agos box run -- sh -c "cat \"\$HOME/.config/chromium-box/marker\"") == persisted ]]
    agos box rm
    rm -rf ~/.local/share/agos-box-profiles' && nothing_left
}

mcp_lists_cdp_and_forward() {
  as_agent 'request() { echo "{\"jsonrpc\": \"2.0\", \"id\": $1, \"method\": \"$2\", \"params\": ${3:-{\}}}"; }
    { request 1 tools/list; } | agos box mcp >/tmp/mcp-cdp
    jq -e "select(.id == 1).result.tools | map(.name) | contains([\"cdp\", \"forward\"])" /tmp/mcp-cdp >/dev/null
    rm -f /tmp/mcp-cdp'
}

tests() {
  make_project
  as_agent 'agos box run -- true; agos box rm'
  trace "$state/before"
  expect - "Chromium exposes CDP over loopback and WebSocket" cdp_works
  expect S8.3 "Chromium keeps its sandbox with CDP enabled" chromium_sandbox_with_cdp
  expect - "MCP lists cdp and forward tools" mcp_lists_cdp_and_forward
  as_agent 'agos box rm'
  expect S8.5 "nothing is left after CDP box is removed" nothing_left
  expect - "two boxes both forward port 3000 without colliding" two_boxes_forward_3000
  expect S8.5 "forward cleans up on agos box rm" forward_cleans_on_rm
  expect S8.5 "forward --stay exits cleanly on agos box rm" forward_stay_exits_on_rm
  expect - "default box remains 100% ephemeral" ephemeral_by_default
  expect - "--profile persists browser data across restarts" persistent_profile_works
  timed "cdp, forward, profile"
}
