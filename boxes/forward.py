"""Port forwarding and Chrome DevTools Protocol (CDP) helpers for a box.

Every forwarded port uses a Unix domain socket inside /run/box (which is already bind-mounted
between the box and the host) bridged by socat. That keeps default box startup and idle RAM
untouched, avoids host port collisions between boxes, and leaves nothing behind when the box ends.
"""

import contextlib
import json
import os
import signal
import socket
import time

from box import quiet, systemctl
from screen import Failed, only_one

DEFAULT_CDP_PORT = 9222
SOCAT = "@tools@/socat"
MAX_HTTP_BYTES = 1 << 20  # 1 MiB


def _check_port(port, allow_zero=False):
    low = 0 if allow_zero else 1
    if not isinstance(port, int) or port < low or port > 65535:
        raise Failed(f"port must be between {low} and 65535, got {port}")


def socket_path(box, port):
    return f"{box.dir}/fwd-{port}.sock"


def port_file(box, port):
    return f"{box.dir}/fwd-{port}.port"


def stay_port_file(box, port):
    return f"{box.dir}/fwds-{port}-{os.getpid()}.port"


def unit_name(box, port):
    return f"agos-box-fwd-{box.name}-{port}.service"


def stay_unit_name(box, port):
    return f"agos-box-fwds-{box.name}-{port}-{os.getpid()}.service"


def _unix_alive(path):
    if not os.path.exists(path):
        return False
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
        probe.settimeout(0.5)
        try:
            probe.connect(path)
            return True
        except OSError:
            return False


def _unit_state(unit):
    """Returns (active_state, main_pid) for a user systemd unit."""
    res = systemctl("show", "--property=ActiveState", "--property=MainPID", unit)
    state, pid = "", 0
    for line in res.stdout.splitlines():
        key, sep, val = line.partition("=")
        if not sep:
            continue
        if key == "ActiveState":
            state = val.strip()
        elif key == "MainPID":
            with contextlib.suppress(ValueError):
                pid = int(val.strip())
    return state, pid


def _listening_inodes(port, loopback_only=False):
    """Returns socket inodes listening on IPv4 TCP PORT from /proc/net/tcp."""
    hex_port = f"{port:04X}"
    allowed = {f"0100007F:{hex_port}"} if loopback_only else {f"0100007F:{hex_port}", f"00000000:{hex_port}"}
    inodes = set()
    try:
        with open("/proc/net/tcp") as file:
            next(file, None)
            for line in file:
                parts = line.split()
                if len(parts) >= 10 and parts[3] == "0A" and parts[1].upper() in allowed:
                    inodes.add(parts[9])
    except OSError:
        return set()
    return inodes


def _port_listening(port):
    """True if any IPv4 TCP listener is bound to PORT on loopback or wildcard."""
    return bool(_listening_inodes(port, loopback_only=False))


def _pid_owns_listener(pid, port):
    """True iff process PID holds the listening socket inode for 127.0.0.1:PORT."""
    if pid <= 0:
        return False
    inodes = _listening_inodes(port, loopback_only=True)
    if not inodes:
        return False
    fd_dir = f"/proc/{pid}/fd"
    try:
        entries = os.listdir(fd_dir)
    except OSError:
        return False
    targets = {f"socket:[{inode}]" for inode in inodes}
    for entry in entries:
        try:
            if os.readlink(f"{fd_dir}/{entry}") in targets:
                return True
        except OSError:
            continue
    return False


def _unit_owns_port(unit, port):
    state, pid = _unit_state(unit)
    return state == "active" and _pid_owns_listener(pid, port)


def _read_active_port(box, port):
    try:
        with open(port_file(box, port)) as file:
            value = int(file.read().strip())
    except (OSError, ValueError):
        return None
    if 1 <= value <= 65535 and _unit_owns_port(unit_name(box, port), value):
        return value
    return None


def _pick_free_port(preferred=None):
    if preferred is not None and not _port_listening(preferred):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                probe.bind(("127.0.0.1", preferred))
                return preferred
            except OSError:
                pass
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def _choose_host_port(port, host_port):
    if host_port is None:
        return _pick_free_port(port)
    _check_port(host_port, allow_zero=True)
    if host_port == 0:
        return _pick_free_port()
    if _port_listening(host_port):
        raise Failed(f"host port 127.0.0.1:{host_port} is already in use")
    return host_port


def _socat_args(listen_port, unix_sock):
    return [
        SOCAT,
        "-d1",
        f"TCP-LISTEN:{listen_port},bind=127.0.0.1,fork,reuseaddr",
        f"UNIX-CONNECT:{unix_sock}",
    ]


def ensure_box_socket(box, port):
    """Starts socat inside the box to expose 127.0.0.1:PORT as /run/box/fwd-PORT.sock."""
    _check_port(port)
    sock = socket_path(box, port)
    if _unix_alive(sock):
        return sock
    script = (
        'sock=$1; pidfile=$2; port=$3; '
        'if [ -S "$sock" ] && [ -s "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then exit 0; fi; '
        'rm -f "$sock"; '
        'setsid --fork sh -c \'echo $$ >"$1"; exec socat "UNIX-LISTEN:$2,fork,reuseaddr,mode=0600" "TCP:127.0.0.1:$3"\' '
        'sh "$pidfile" "$sock" "$port" </dev/null >/run/box/fwd-"$port".log 2>&1'
    )
    done = quiet(*box.exec(), "sh", "-c", script, "sh", f"/run/box/fwd-{port}.sock", f"/run/box/fwd-{port}.pid", str(port))
    if done.returncode != 0:
        raise Failed(f"cannot start box forwarder for port {port}: {(done.stdout + done.stderr).strip()}")
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        if os.path.exists(sock):
            return sock
        time.sleep(0.005)
    raise Failed(f"forwarder socket for port {port} did not appear")


def _wait_owned_port(port, unit, timeout=3.0):
    """Waits until UNIT is active and its MainPID owns the listener on 127.0.0.1:PORT."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        state, pid = _unit_state(unit)
        if state == "active" and _pid_owns_listener(pid, port):
            return True
        if state in ("failed", "inactive"):
            return False
        time.sleep(0.005)
    return False


def _write_port(path, value):
    tmp = f"{path}.tmp"
    with open(tmp, "w") as file:
        file.write(f"{value}\n")
    os.replace(tmp, path)


def _launch_socat_unit(box, port, unit, sock, host_port):
    attempts = 3 if host_port in (None, 0) else 1
    for attempt in range(attempts):
        chosen = _choose_host_port(port, host_port if attempt == 0 else 0)
        started = quiet(
            "@systemd@/systemd-run", "--user", "--quiet", "--collect",
            f"--unit={unit}", "--slice=agos-box.slice",
            "--expand-environment=no", "--setenv=PATH",
            f"--description=Forward port {port} of box {box.name}",
            "-p", f"BindsTo={box.unit}",
            "-p", f"After={box.unit}",
            "-p", "KillMode=control-group",
            "-p", "TimeoutStopSec=3",
            *_socat_args(chosen, sock),
        )
        if started.returncode != 0:
            raise Failed(f"cannot start forwarder for port {port}: {started.stderr.strip()}")
        if _wait_owned_port(chosen, unit):
            return chosen
        systemctl("stop", unit)
    if host_port not in (None, 0):
        raise Failed(f"host port 127.0.0.1:{host_port} could not be bound by box {box.name}")
    raise Failed(f"forwarder for port {port} did not become ready")


def _forward_stay(box, port, sock, host_port):
    unit = stay_unit_name(box, port)
    pfile = stay_port_file(box, port)
    stopping = False

    def _stop(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    try:
        with only_one(box, "forward"):
            sock = sock or ensure_box_socket(box, port)
            chosen = _launch_socat_unit(box, port, unit, sock, host_port)
            _write_port(pfile, chosen)
        print(f"127.0.0.1:{chosen}", flush=True)
        while not stopping:
            if not os.path.exists(box.screen) or not os.path.exists(sock):
                break
            state, _ = _unit_state(unit)
            if state != "active":
                break
            time.sleep(0.25)
    finally:
        systemctl("stop", unit)
        with contextlib.suppress(FileNotFoundError):
            os.remove(pfile)


def start_forward(box, port, host_port=None, stay=False, sock=None):
    """Forwards box TCP PORT to host 127.0.0.1 using socat. Returns '127.0.0.1:HOST_PORT'."""
    _check_port(port)
    if stay:
        _forward_stay(box, port, sock, host_port)
        return None

    with only_one(box, "forward"):
        active = _read_active_port(box, port)
        if active is not None and host_port in (None, 0, active):
            if sock is not None or _unix_alive(socket_path(box, port)):
                return f"127.0.0.1:{active}"
        if host_port not in (None, 0) and host_port != active:
            _check_port(host_port)
            if _port_listening(host_port):
                raise Failed(f"host port 127.0.0.1:{host_port} is already in use")

        pfile = port_file(box, port)
        unit = unit_name(box, port)
        # Always stop any existing unit so unit state and .port file can never desync.
        systemctl("stop", unit)
        with contextlib.suppress(FileNotFoundError):
            os.remove(pfile)

        sock = sock or ensure_box_socket(box, port)
        chosen = _launch_socat_unit(box, port, unit, sock, host_port)
        _write_port(pfile, chosen)
        return f"127.0.0.1:{chosen}"


def stop_forward(box, port):
    """Stops forwarding PORT for this box."""
    _check_port(port)
    if not os.path.isdir(box.dir):
        systemctl("stop", unit_name(box, port))
        return
    with only_one(box, "forward"):
        systemctl("stop", unit_name(box, port))
        with contextlib.suppress(FileNotFoundError):
            os.remove(port_file(box, port))
        if box.alive():
            pfile = f"/run/box/fwd-{port}.pid"
            sock = f"/run/box/fwd-{port}.sock"
            quiet(*box.exec(), "sh", "-c",
                  'if [ -s "$1" ]; then kill "$(cat "$1")" 2>/dev/null || true; rm -f "$1"; fi; rm -f "$2"',
                  "sh", pfile, sock)


def list_forwards(box):
    """Lists active port forwards for this box."""
    rows = []
    if os.path.isdir(box.dir):
        for entry in sorted(os.listdir(box.dir)):
            if entry.startswith("fwd-") and entry.endswith(".port"):
                raw = entry[4:-5]
                if not raw.isdigit():
                    continue
                port = int(raw)
                active = _read_active_port(box, port)
                if active is not None:
                    rows.append(f"{port}\t127.0.0.1:{active}")
    return "\n".join(rows) or "no forwards"


def _http_get_unix(unix_sock, path, port, timeout=2.0):
    """Reads an HTTP/1.1 response from a Unix socket with bounded time and size."""
    deadline = time.monotonic() + timeout
    req = f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode()

    def _remaining():
        left = deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError("HTTP read timed out")
        return left

    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(_remaining())
        conn.connect(unix_sock)
        conn.sendall(req)
        buf = b""
        while b"\r\n\r\n" not in buf:
            conn.settimeout(_remaining())
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
            if len(buf) > MAX_HTTP_BYTES:
                raise Failed("CDP HTTP response exceeded 1 MiB")
        header, sep, body = buf.partition(b"\r\n\r\n")
        if not sep:
            return None, b""
        lines = header.decode("latin1", errors="replace").split("\r\n")
        parts = lines[0].split()
        code = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else None
        length = None
        for line in lines[1:]:
            if line.lower().startswith("content-length:"):
                raw_len = line.split(":", 1)[1].strip()
                if raw_len.isdigit():
                    length = int(raw_len)
                break
        if length is not None and length > MAX_HTTP_BYTES:
            raise Failed("CDP HTTP response exceeded 1 MiB")
        while length is None or len(body) < length:
            conn.settimeout(_remaining())
            chunk = conn.recv(65536)
            if not chunk:
                break
            body += chunk
            if len(header) + len(body) > MAX_HTTP_BYTES:
                raise Failed("CDP HTTP response exceeded 1 MiB")
        if length is not None:
            body = body[:length]
    return code, body


def cdp(box, host_port: int = 0):
    """Print the Chromium CDP endpoint (URL and WebSocket debugger URL) forwarded to host loopback."""
    cdp_port = DEFAULT_CDP_PORT
    with only_one(box, "forward"):
        sock = ensure_box_socket(box, cdp_port)
        info = None
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            try:
                code, body = _http_get_unix(sock, "/json/version", cdp_port)
                if code == 200:
                    parsed = json.loads(body.decode("utf-8"))
                    if isinstance(parsed, dict):
                        info = parsed
                        break
            except (OSError, ValueError):
                pass
            time.sleep(0.05)
        if info is None:
            raise Failed(
                f"no browser is listening for CDP on port {cdp_port}. "
                "Start one with: agos box open URL"
            )
    target = start_forward(box, cdp_port, host_port=host_port if host_port else None, sock=sock)
    ws_url = info.get("webSocketDebuggerUrl", "")
    if ws_url:
        ws_url = ws_url.replace(f"127.0.0.1:{cdp_port}", target).replace(f"localhost:{cdp_port}", target)
    return json.dumps({
        "url": f"http://{target}",
        "webSocketDebuggerUrl": ws_url,
        "browser": info.get("Browser", ""),
        "protocolVersion": info.get("Protocol-Version", ""),
        "socket": sock,
    })
