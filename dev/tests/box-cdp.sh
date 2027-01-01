# shellcheck shell=bash disable=SC2034,SC2154
# Browser CDP, host-to-box port forwarding, and opt-in persistent profiles. dev/vm runs this.
builds=()
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

cdp_ws_py='
import base64, hashlib, json, os, socket, struct, sys, urllib.parse

def cdp_call(ws_url, method, params=None, msg_id=1):
    u = urllib.parse.urlparse(ws_url)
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

    body_dict = {"id": msg_id, "method": method}
    if params is not None:
        body_dict["params"] = params
    payload = json.dumps(body_dict).encode()
    mask = os.urandom(4)
    length = len(payload)
    if length < 126:
        hdr = bytearray([0x81, 0x80 | length])
    elif length < 65536:
        hdr = bytearray([0x81, 0xFE]) + struct.pack("!H", length)
    else:
        hdr = bytearray([0x81, 0xFF]) + struct.pack("!Q", length)
    s.sendall(hdr + mask + bytearray(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def read_exact(n):
        nonlocal rest
        while len(rest) < n:
            chunk = s.recv(65536)
            if not chunk:
                raise RuntimeError("EOF reading WS frame")
            rest += chunk
        out, rest = rest[:n], rest[n:]
        return out

    while True:
        _, b1 = read_exact(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack("!H", read_exact(2))[0]
        elif n == 127:
            n = struct.unpack("!Q", read_exact(8))[0]
        data = read_exact(n)
        msg = json.loads(data.decode())
        if msg.get("id") == msg_id:
            s.close()
            if "error" in msg:
                raise RuntimeError(f"CDP error: {msg}")
            return msg["result"]
'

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
    python3 - "$ws" <<PY
'"$cdp_ws_py"'
res = cdp_call(sys.argv[1], "Browser.getVersion")
print("CDP WS reply:", res)
assert "product" in res, res
PY'
}

chromium_sandbox_with_cdp() {
  as_agent 'agos box open "data:text/html,<title>sandbox cdp</title>"
    found=0
    for _ in $(seq 50); do
      if agos box windows | grep -q "sandbox cdp"; then found=1; break; fi
      sleep 0.1
    done
    ((found)) || { echo "sandbox cdp window did not appear"; agos box windows; exit 1; }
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

two_boxes_cdp_and_occupied_port() {
  as_agent 'git worktree add -q ../app-two
    for app in app app-two; do
      cd ~/dev/$app
      agos box open "data:text/html,<title>cdp-$app</title>"
      ok=0
      for _ in $(seq 80); do
        if agos box windows | grep -q "cdp-$app"; then ok=1; break; fi
        sleep 0.1
      done
      ((ok)) || { echo "window cdp-$app did not appear"; exit 1; }
    done
    # Two boxes calling agos box cdp concurrently must get distinct ports pointing to their own browser.
    cd ~/dev/app
    agos box cdp >/tmp/cdp-1.json &
    p1=$!
    cd ~/dev/app-two
    agos box cdp >/tmp/cdp-2.json &
    p2=$!
    wait "$p1" "$p2"
    u1=$(jq -r .url /tmp/cdp-1.json)
    u2=$(jq -r .url /tmp/cdp-2.json)
    echo "box1=$u1 box2=$u2"
    [[ $u1 != "$u2" ]]
    curl -fsS "$u1/json/list" | grep -q "cdp-app"
    if curl -fsS "$u1/json/list" | grep -q "cdp-app-two"; then
      echo "box1 CDP pointed at box2!"; exit 1
    fi
    curl -fsS "$u2/json/list" | grep -q "cdp-app-two"
    # Occupied explicit port must be refused cleanly, never claiming the other listener.
    busy_port=$(python3 -c "import socket; s=socket.socket(); s.bind((\"127.0.0.1\", 0)); print(s.getsockname()[1]); s.close()")
    python3 -m http.server "$busy_port" --bind 127.0.0.1 >/dev/null 2>&1 &
    srv=$!
    for _ in $(seq 30); do curl -fsS "http://127.0.0.1:$busy_port/" >/dev/null 2>&1 && break; sleep 0.05; done
    cd ~/dev/app
    if agos box cdp "$busy_port" >/tmp/bad-cdp 2>&1; then
      echo "cdp unexpectedly succeeded on occupied port $busy_port: $(cat /tmp/bad-cdp)"; kill "$srv" 2>/dev/null || true; exit 1
    fi
    if agos box forward 3000 "$busy_port" >/tmp/bad-fwd 2>&1; then
      echo "forward unexpectedly succeeded on occupied port $busy_port: $(cat /tmp/bad-fwd)"; kill "$srv" 2>/dev/null || true; exit 1
    fi
    kill "$srv" 2>/dev/null || true
    wait "$srv" 2>/dev/null || true
    rm -f /tmp/cdp-1.json /tmp/cdp-2.json /tmp/bad-cdp /tmp/bad-fwd
    agos box rm
    cd ~/dev/app-two
    agos box rm
    cd ~/dev/app
    git worktree remove --force ../app-two
    git branch -q -D app-two' && nothing_left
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
    if curl -fsS --max-time 1 "http://$a1/who.txt" >/dev/null 2>&1; then
      echo "port $a1 is still reachable after --stop"; exit 1
    fi
    agos box rm
    cd ~/dev/app-two
    agos box rm
    cd ~/dev/app
    # --list and --stop must not start a box when none is running
    [[ $(agos box forward --list) == "no forwards" ]]
    agos box forward --stop 3000
    [[ $(agos box list) == "no boxes" ]]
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
    if curl -fsS --max-time 1 "http://$addr/" >/dev/null 2>&1; then
      echo "port $addr is still reachable after agos box rm"; exit 1
    fi' && nothing_left
}

forward_stay_sigkill_and_bg_safe() {
  as_agent 'agos box run --detach -- python3 -m http.server 3000
    agos box run -- curl -fsS --retry 10 --retry-connrefused --retry-delay 0.2 http://127.0.0.1:3000/ >/dev/null
    # Start a background forward first
    bg=$(agos box forward 3000)
    curl -fsS "http://$bg/" >/dev/null
    # Start --stay alongside it, verify Ctrl+C/TERM on --stay keeps bg forward alive
    agos box forward --stay 3000 >/tmp/fwd-stay.out &
    pid=$!
    for _ in $(seq 50); do [[ -s /tmp/fwd-stay.out ]] && break; sleep 0.1; done
    stay=$(cat /tmp/fwd-stay.out)
    [[ $stay == 127.0.0.1:* && $stay != "$bg" ]]
    curl -fsS "http://$stay/" >/dev/null
    kill -TERM "$pid"
    wait "$pid" || true
    curl -fsS "http://$bg/" >/dev/null
    # Now start another --stay and SIGKILL it; agos box rm must tear down its systemd unit too
    rm -f /tmp/fwd-stay.out
    agos box forward --stay 3000 >/tmp/fwd-stay.out &
    pid=$!
    for _ in $(seq 50); do [[ -s /tmp/fwd-stay.out ]] && break; sleep 0.1; done
    stay2=$(cat /tmp/fwd-stay.out)
    [[ $stay2 == 127.0.0.1:* ]]
    curl -fsS "http://$stay2/" >/dev/null
    kill -KILL "$pid"
    wait "$pid" 2>/dev/null || true
    agos box rm
    if curl -fsS --max-time 1 "http://$stay2/" >/dev/null 2>&1; then
      echo "SIGKILLed --stay port $stay2 survived agos box rm"; exit 1
    fi
    rm -f /tmp/fwd-stay.out' && nothing_left
}

idle_cleanup_keeps_active_forward() {
  as_agent 'agos box run --detach -- python3 -m http.server 3000
    agos box run -- curl -fsS --retry 10 --retry-connrefused --retry-delay 0.2 http://127.0.0.1:3000/ >/dev/null
    addr=$(agos box forward 3000)
    # Hold an open TCP connection to the forwarded port
    python3 - "$addr" <<"PY" &
import socket, sys, time
host, port = sys.argv[1].rsplit(":", 1)
s = socket.create_connection((host, int(port)), timeout=5)
s.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\n")
time.sleep(6)
s.close()
PY
    client=$!
    sleep 0.5
    touch -d "-31 minutes" ~/.local/share/agos-box/live/*/used
    systemctl --user start agos-box-clean
    if ! agos box list | grep -q MB; then
      echo "box was cleaned up while a forward connection was active"; kill "$client" 2>/dev/null || true; exit 1
    fi
    kill "$client" 2>/dev/null || true
    wait "$client" 2>/dev/null || true
    sleep 0.5
    touch -d "-31 minutes" ~/.local/share/agos-box/live/*/used
    systemctl --user start agos-box-clean
    agos box list | grep -q "no boxes"' && nothing_left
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
    if agos box --profile "../bad" run -- true 2>/dev/null; then
      echo "invalid profile name was accepted"; exit 1
    fi
    agos box --profile testprof open "data:text/html,<title>prof 1</title>"
    found=0
    for _ in $(seq 50); do
      if agos box windows | grep -q "prof 1"; then found=1; break; fi
      sleep 0.1
    done
    ((found)) || { echo "prof 1 window did not appear"; agos box windows; exit 1; }
    agos box list | tee /dev/stderr | grep -q "profile:testprof"
    if agos box --profile otherprof run -- true 2>/dev/null; then
      echo "mismatched profile on running box was accepted"; exit 1
    fi
    # Refused profile on a second worktree box must not leak a box dir
    git worktree add -q ../app-two
    cd ../app-two
    if agos box --profile testprof run -- true 2>/dev/null; then
      echo "second box was allowed to reuse active profile testprof"; exit 1
    fi
    if ls -d ~/.local/share/agos-box/live/app-two-* 2>/dev/null; then
      echo "refused profile leaked a live box dir"; exit 1
    fi
    cd ~/dev/app
    git worktree remove --force ../app-two
    git branch -q -D app-two
    # Set a real persistent cookie via CDP
    info=""
    for _ in $(seq 80); do
      if info=$(agos box cdp 2>/dev/null); then break; fi
      sleep 0.1
    done
    [[ -n $info ]] || { agos box cdp; exit 1; }
    ws=$(jq -r .webSocketDebuggerUrl <<<"$info")
    python3 - "$ws" <<PY
'"$cdp_ws_py"'
import time
cdp_call(sys.argv[1], "Storage.setCookies", {"cookies": [{
    "name": "agos_persist",
    "value": "keep-me-123",
    "domain": "example.invalid",
    "path": "/",
    "expires": time.time() + 86400 * 30,
}]})
res = cdp_call(sys.argv[1], "Storage.getCookies")
cookies = {c["name"]: c["value"] for c in res["cookies"]}
print("cookies before restart:", cookies)
assert cookies.get("agos_persist") == "keep-me-123", cookies
PY
    agos box rm
    # Fresh box reuses the profile cleanly even if SingletonLock was left behind
    ln -sf box-1 ~/.local/share/agos-box-profiles/testprof/SingletonLock
    agos box --profile testprof open "data:text/html,<title>prof 2</title>"
    found=0
    for _ in $(seq 50); do
      if agos box windows | grep -q "prof 2"; then found=1; break; fi
      sleep 0.1
    done
    ((found)) || { echo "prof 2 window did not appear"; agos box windows; exit 1; }
    info=""
    for _ in $(seq 80); do
      if info=$(agos box cdp 2>/dev/null); then break; fi
      sleep 0.1
    done
    [[ -n $info ]] || { agos box cdp; exit 1; }
    ws=$(jq -r .webSocketDebuggerUrl <<<"$info")
    python3 - "$ws" <<PY
'"$cdp_ws_py"'
res = cdp_call(sys.argv[1], "Storage.getCookies")
cookies = {c["name"]: c["value"] for c in res["cookies"]}
print("cookies after restart:", cookies)
assert cookies.get("agos_persist") == "keep-me-123", cookies
PY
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
  expect - "two boxes get distinct CDP ports and occupied port is refused" two_boxes_cdp_and_occupied_port
  expect - "two boxes both forward port 3000 without colliding" two_boxes_forward_3000
  expect S8.5 "forward cleans up on agos box rm" forward_cleans_on_rm
  expect S8.5 "forward --stay survives SIGKILL and keeps bg forward alive" forward_stay_sigkill_and_bg_safe
  expect - "active forward connection prevents 30 min idle cleanup" idle_cleanup_keeps_active_forward
  expect - "default box remains 100% ephemeral" ephemeral_by_default
  expect - "--profile persists real Chromium cookie across restarts" persistent_profile_works
  timed "cdp, forward, profile"
}
